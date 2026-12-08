package main

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"strings"
	"unicode"
	"unicode/utf8"
)

const (
	buildID     = "1.5.0"
	wireVersion = 3
	maxFrame    = 64 * 1024
	maxRead     = 32 * 1024
	maxFile     = 4 * 1024 * 1024
	maxTrash    = 64
	maxPath     = 4095
)

const (
	helloOp byte = iota + 1
	listOp
	statOp
	readOp
	beginOp
	chunkOp
	commitOp
	createOp
	renameOp
	trashOp
	listTrashOp
	restoreOp
	emptyTrashOp
	readRecoveryOp
	listCheckpointsOp
	checkpointPreviewOp
	readCheckpointOp
	rollbackCheckpointOp
	purgeCheckpointOp
)

const (
	gitResolveOp  byte = 45
	gitConflictOp byte = 47
)

type status byte

const (
	ok status = iota
	invalid
	denied
	missing
	limit
	failed
	unsupported
	conflict
	uncertain
	checkpointLimit
	checkpointReferenced
	noLongerUndoable
)

var errFrame = errors.New("invalid frame")

type frame struct {
	code    byte
	id      uint32
	payload []byte
}

func readFrame(input io.Reader) (frame, error) {
	var size [4]byte
	if _, err := io.ReadFull(input, size[:]); err != nil {
		return frame{}, err
	}
	n := binary.BigEndian.Uint32(size[:])
	if n < 5 || n > maxFrame {
		return frame{}, errFrame
	}
	data := make([]byte, n)
	if _, err := io.ReadFull(input, data); err != nil {
		return frame{}, io.ErrUnexpectedEOF
	}
	return frame{data[0], binary.BigEndian.Uint32(data[1:5]), data[5:]}, nil
}

func writeFrame(output io.Writer, id uint32, code status, body any) error {
	if body == nil || (code != ok && code != uncertain && code != conflict) {
		body = struct{}{}
	}
	payload, err := json.Marshal(body)
	if err != nil {
		return err
	}
	if len(payload) > maxFrame-5 {
		return errFrame
	}
	data := make([]byte, 9+len(payload))
	binary.BigEndian.PutUint32(data[:4], uint32(5+len(payload)))
	data[4] = byte(code)
	binary.BigEndian.PutUint32(data[5:9], id)
	copy(data[9:], payload)
	n, err := output.Write(data)
	if err == nil && n != len(data) {
		return io.ErrShortWrite
	}
	return err
}

type request struct {
	version        int
	path           string
	cursor         string
	offset         int
	size           int
	sha256         string
	expected       string
	data           []byte
	kind           string
	destination    string
	id             string
	ids            []string
	operationID    string
	image          string
	expectedBefore string
	changes        []transactionChange
	index          int
}

// Each opcode has a closed object schema. Reject duplicates and null before decoding.
func parseRequest(op byte, payload []byte) (request, bool) {
	if !utf8.Valid(payload) {
		return request{}, false
	}
	var r request
	var fields map[string]any
	switch op {
	case helloOp:
		fields = map[string]any{"version": &r.version}
	case listOp:
		fields = map[string]any{"path": &r.path, "cursor": &r.cursor}
	case statOp:
		fields = map[string]any{"path": &r.path}
	case trashOp:
		fields = map[string]any{"path": &r.path, "operationId": &r.operationID}
	case readOp:
		fields = map[string]any{"path": &r.path, "offset": &r.offset}
	case beginOp:
		fields = map[string]any{"path": &r.path, "size": &r.size, "sha256": &r.sha256, "expected": &r.expected, "operationId": &r.operationID}
	case chunkOp:
		fields = map[string]any{"offset": &r.offset, "data": &r.data}
	case commitOp, listTrashOp, listCheckpointsOp:
		fields = map[string]any{}
	case createOp:
		fields = map[string]any{"path": &r.path, "kind": &r.kind, "operationId": &r.operationID}
	case renameOp:
		fields = map[string]any{"path": &r.path, "destination": &r.destination, "operationId": &r.operationID}
	case restoreOp:
		fields = map[string]any{"id": &r.id, "operationId": &r.operationID}
	case checkpointPreviewOp, purgeCheckpointOp:
		fields = map[string]any{"id": &r.id}
	case emptyTrashOp:
		fields = map[string]any{"ids": &r.ids}
	case readRecoveryOp:
		fields = map[string]any{"id": &r.id, "offset": &r.offset}
	case readCheckpointOp:
		fields = map[string]any{"id": &r.id, "image": &r.image, "offset": &r.offset}
	case rollbackCheckpointOp:
		fields = map[string]any{"id": &r.id, "operationId": &r.operationID, "expectedBefore": &r.expectedBefore}
	case gitResolveOp:
		fields = map[string]any{"path": &r.path, "expected": &r.expected}
	case gitConflictOp:
		fields = map[string]any{"path": &r.path}
	case beginTransactionOp:
		fields = map[string]any{"operationId": &r.operationID, "changes": &r.changes}
	case transactionChunkOp:
		fields = map[string]any{"index": &r.index, "offset": &r.offset, "data": &r.data}
	case commitTransactionOp, recoverTransactionsOp:
		fields = map[string]any{}
	case undoTransactionOp:
		fields = map[string]any{"id": &r.id, "operationId": &r.operationID}
	default:
		return request{}, false
	}

	decoder := json.NewDecoder(bytes.NewReader(payload))
	start, err := decoder.Token()
	if err != nil || start != json.Delim('{') {
		return request{}, false
	}
	for decoder.More() {
		key, err := decoder.Token()
		if err != nil {
			return request{}, false
		}
		name, valid := key.(string)
		target, known := fields[name]
		if !valid || !known {
			return request{}, false
		}
		var value json.RawMessage
		if err := decoder.Decode(&value); err != nil || bytes.Equal(value, []byte("null")) ||
			json.Unmarshal(value, target) != nil {
			return request{}, false
		}
		if name == "cursor" && !validHex(r.cursor, 32) {
			return request{}, false
		}
		delete(fields, name)
	}
	end, err := decoder.Token()
	if err != nil || end != json.Delim('}') {
		return request{}, false
	}
	if op == listOp {
		delete(fields, "cursor")
	}
	if _, err := decoder.Token(); err != io.EOF || len(fields) != 0 {
		return request{}, false
	}
	switch op {
	case beginTransactionOp:
		return r, validHex(r.operationID, 32) && validTransactionChanges(r.changes)
	case transactionChunkOp:
		return r, r.index >= 0 && r.index < maxTransactionFiles && validOffset(r.offset) && len(r.data) > 0 && len(r.data) <= maxRead && len(r.data) <= maxFile-r.offset
	case undoTransactionOp:
		return r, validHex(r.id, 32) && validHex(r.operationID, 32) && r.id != r.operationID
	case listOp, statOp:
		return r, r.path == "" || validRelativePath(r.path)
	case readOp:
		return r, validRelativePath(r.path) && validOffset(r.offset)
	case beginOp:
		return r, validRelativePath(r.path) && r.size >= 0 && r.size <= maxFile &&
			validHex(r.sha256, 64) && validHex(r.expected, 64) && validHex(r.operationID, 32)
	case chunkOp:
		return r, validOffset(r.offset) && len(r.data) > 0 && len(r.data) <= maxRead && len(r.data) <= maxFile-r.offset
	case createOp:
		return r, validRelativePath(r.path) && validHex(r.operationID, 32) && (r.kind == "file" || r.kind == "directory")
	case renameOp:
		return r, validRelativePath(r.path) && validRelativePath(r.destination) && validHex(r.operationID, 32)
	case trashOp:
		return r, validRelativePath(r.path) && validHex(r.operationID, 32)
	case restoreOp:
		return r, validHex(r.id, 32) && validHex(r.operationID, 32)
	case checkpointPreviewOp, purgeCheckpointOp:
		return r, validHex(r.id, 32)
	case readCheckpointOp:
		return r, validHex(r.id, 32) && validOffset(r.offset) && (r.image == "before" || r.image == "current")
	case rollbackCheckpointOp:
		return r, validHex(r.id, 32) && validHex(r.operationID, 32) &&
			r.id != r.operationID && validHex(r.expectedBefore, 64)
	case readRecoveryOp:
		return r, validHex(r.id, 32) && validOffset(r.offset)
	case gitResolveOp:
		return r, validRelativePath(r.path) && validHex(r.expected, 64)
	case gitConflictOp:
		return r, validRelativePath(r.path)
	case emptyTrashOp:
		if len(r.ids) > maxTrash {
			return request{}, false
		}
		seen := make(map[string]bool, len(r.ids))
		for _, id := range r.ids {
			if !validHex(id, 32) || seen[id] {
				return request{}, false
			}
			seen[id] = true
		}
	}
	return r, true
}

func validOffset(offset int) bool { return offset >= 0 && offset < maxFile }

func validHex(value string, length int) bool {
	return len(value) == length && strings.IndexFunc(value, func(r rune) bool {
		return !((r >= '0' && r <= '9') || (r >= 'a' && r <= 'f'))
	}) == -1
}

func validRelativePath(path string) bool {
	if len(path) == 0 || len(path) > maxPath || !utf8.ValidString(path) {
		return false
	}
	for _, component := range strings.Split(path, "/") {
		if !validComponent(component) || strings.HasPrefix(component, ".fusion-") {
			return false
		}
	}
	return true
}

func validComponent(s string) bool {
	return s != "" && len(s) <= 255 && s != "." && s != ".." && strings.IndexFunc(s, func(r rune) bool {
		return r == utf8.RuneError || r == '/' || r == '\\' || unicode.IsControl(r)
	}) == -1
}

type server struct {
	arch   string
	root   string
	access func(byte, request) (any, status)
}

func (s server) serve(input io.Reader, output io.Writer) error {
	var previous uint32
	for {
		msg, err := readFrame(input)
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
		if msg.id <= previous {
			return errFrame
		}
		first := previous == 0
		previous = msg.id
		var body any
		code := invalid
		switch {
		case first && msg.code == helloOp:
			req, valid := parseRequest(msg.code, msg.payload)
			if valid && req.version != wireVersion {
				code = unsupported
			}
			if valid && req.version == wireVersion {
				code = ok
				body = map[string]any{
					"version": wireVersion, "build": buildID, "arch": s.arch, "root": s.root,
					"capabilities": []string{"list", "stat", "read", "write", "trash", "checkpoints", "transactions", "gitConflict"},
					"maxFrame":     maxFrame, "maxRead": maxRead, "maxFile": maxFile,
				}
			}
		case !first && ((msg.code >= listOp && msg.code <= purgeCheckpointOp) || isTransactionOp(msg.code) || msg.code == gitResolveOp || msg.code == gitConflictOp):
			if req, valid := parseRequest(msg.code, msg.payload); valid {
				body, code = s.access(msg.code, req)
			}
		case !first && msg.code != helloOp:
			code = unsupported
		}
		if err := writeFrame(output, msg.id, code, body); err != nil {
			return err
		}
		if first && code != ok {
			return errFrame
		}
	}
}
