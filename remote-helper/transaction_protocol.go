package main

import (
	"bytes"
	"encoding/json"
	"io"
	"strings"
)

const (
	beginTransactionOp byte = 40 + iota
	transactionChunkOp
	commitTransactionOp
	undoTransactionOp
	recoverTransactionsOp
)

const (
	maxTransactionFiles   = 32
	maxTransactionBytes   = 16 * 1024 * 1024
	maxTransactionPaths   = 24 * 1024
	maxTransactions       = 50
	maxTransactionRecords = 256
)

type transactionChange struct {
	Path           string `json:"path"`
	Kind           string `json:"kind"`
	ExpectedSHA256 string `json:"expectedSHA256"`
	Size           int    `json:"size"`
	SHA256         string `json:"sha256"`
}

// Nested changes have the same closed, duplicate-free schema as the outer request.
func (c *transactionChange) UnmarshalJSON(raw []byte) error {
	d := json.NewDecoder(bytes.NewReader(raw))
	start, err := d.Token()
	if err != nil || start != json.Delim('{') {
		return errFrame
	}
	fields := map[string]any{"path": &c.Path, "kind": &c.Kind, "expectedSHA256": &c.ExpectedSHA256, "size": &c.Size, "sha256": &c.SHA256}
	for d.More() {
		key, err := d.Token()
		name, valid := key.(string)
		target, known := fields[name]
		if err != nil || !valid || !known {
			return errFrame
		}
		var value json.RawMessage
		if d.Decode(&value) != nil || bytes.Equal(value, []byte("null")) || json.Unmarshal(value, target) != nil {
			return errFrame
		}
		delete(fields, name)
	}
	if end, err := d.Token(); err != nil || end != json.Delim('}') || len(fields) != 0 {
		return errFrame
	}
	if _, err := d.Token(); err != io.EOF {
		return errFrame
	}
	return nil
}

func isTransactionOp(op byte) bool { return op >= beginTransactionOp && op <= recoverTransactionsOp }

func validTransactionPath(name string) bool {
	if !validRelativePath(name) {
		return false
	}
	for _, component := range strings.Split(name, "/") {
		if strings.EqualFold(component, ".git") {
			return false
		}
	}
	return true
}

func validTransactionChanges(changes []transactionChange) bool {
	if len(changes) == 0 || len(changes) > maxTransactionFiles {
		return false
	}
	total, paths := 0, 0
	seen := make(map[string]bool)
	for _, c := range changes {
		if !validTransactionPath(c.Path) || seen[c.Path] || c.Size < 0 || c.Size > maxFile {
			return false
		}
		for prior := range seen {
			if strings.HasPrefix(prior, c.Path+"/") || strings.HasPrefix(c.Path, prior+"/") {
				return false
			}
		}
		seen[c.Path] = true
		total += c.Size
		paths += len(c.Path)
		if total > maxTransactionBytes || paths > maxTransactionPaths {
			return false
		}
		switch c.Kind {
		case "create":
			if c.ExpectedSHA256 != "" || !validHex(c.SHA256, 64) {
				return false
			}
		case "modify":
			if !validHex(c.ExpectedSHA256, 64) || !validHex(c.SHA256, 64) {
				return false
			}
		case "delete":
			if !validHex(c.ExpectedSHA256, 64) || c.SHA256 != "" || c.Size != 0 {
				return false
			}
		default:
			return false
		}
	}
	return true
}

type transactionFileResult struct {
	Path   string `json:"path"`
	Kind   string `json:"kind"`
	SHA256 string `json:"sha256"`
}

type transactionReceipt struct {
	ID            string                  `json:"id"`
	State         string                  `json:"state"`
	UndoAvailable bool                    `json:"undoAvailable"`
	Files         []transactionFileResult `json:"files,omitempty"`
	StalePath     string                  `json:"stalePath,omitempty"`
}

type transactionRecovery struct {
	Entries []transactionReceipt `json:"entries"`
}
