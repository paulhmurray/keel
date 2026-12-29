// Package records implements sync v2: a per-user stream of encrypted
// records (spec/web-parity-v1-spec.md §4–§7). The server stores only
// ciphertext under blind keys; it orders changes, enforces optimistic
// concurrency and hands each device what changed since its cursor.
package records

import (
	"context"
	"encoding/json"
	"errors"
)

var (
	// ErrNotFound: the user has no keys yet.
	ErrNotFound = errors.New("not found")
	// ErrVersionMismatch: the keys changed since the caller read them (or
	// another device created them first).
	ErrVersionMismatch = errors.New("key version mismatch")
	// ErrNoKeys: the account cannot move to v2 before its keys exist.
	ErrNoKeys = errors.New("keys not set up")
)

// Keys is the wrapped key material for an account. The server cannot
// unwrap it: the wrapping key comes from the user's passphrase.
type Keys struct {
	WrappedKeys  []byte          `json:"wrapped_keys"`
	KdfSalt      []byte          `json:"kdf_salt"`
	KdfParams    json.RawMessage `json:"kdf_params"`
	RecoveryWrap []byte          `json:"recovery_wrap,omitempty"`
	KeyVersion   int             `json:"key_version"`
}

// State is what a client needs at sign-in to decide its next step.
type State struct {
	SyncVersion int    `json:"sync_version"`
	HasKeys     bool   `json:"has_keys"`
	LatestSeq   int64  `json:"latest_seq"`
	Plan        string `json:"-"`
}

// PushRecord is one record a client sends.
type PushRecord struct {
	Key         []byte `json:"key"`
	BaseVersion int64  `json:"base_version"`
	HLC         string `json:"hlc"`
	Deleted     bool   `json:"deleted"`
	Blob        []byte `json:"blob,omitempty"`
}

// Record is a stored record as the server returns it.
type Record struct {
	Key     []byte `json:"key"`
	Version int64  `json:"version"`
	Seq     int64  `json:"seq"`
	HLC     string `json:"hlc"`
	Deleted bool   `json:"deleted"`
	Blob    []byte `json:"blob,omitempty"`
}

// Accepted reports where an accepted record landed.
type Accepted struct {
	Key     []byte `json:"key"`
	Version int64  `json:"version"`
	Seq     int64  `json:"seq"`
}

// Conflict carries the server's copy of a record the client was behind
// on. Missing is true when the server has no copy at all (the client sent
// a base_version for a record the server never stored).
type Conflict struct {
	Record
	Missing bool `json:"missing,omitempty"`
}

// PushResult is the outcome of one push batch.
type PushResult struct {
	Accepted  []Accepted `json:"accepted"`
	Conflicts []Conflict `json:"conflicts"`
	LatestSeq int64      `json:"latest_seq"`
}

// Store is the persistence the handler needs. pgStore is the real one;
// tests use an in-memory fake with the same semantics.
type Store interface {
	State(ctx context.Context, userID string) (State, error)
	GetKeys(ctx context.Context, userID string) (Keys, error)
	// PutKeys creates the keys (expectedVersion 0) or replaces them
	// (expectedVersion = current key_version). Returns the new version.
	PutKeys(ctx context.Context, userID string, k Keys, expectedVersion int) (int, error)
	// Push applies a batch atomically: every record whose BaseVersion
	// matches the stored version is accepted with the next sequence
	// numbers; the rest come back as conflicts.
	Push(ctx context.Context, userID string, recs []PushRecord) (PushResult, error)
	// Pull returns up to limit records with seq > since, in seq order,
	// stopping early once the blobs returned exceed maxBytes (always at
	// least one record, so a large record can't stall a cursor).
	Pull(ctx context.Context, userID string, since int64, limit int, maxBytes int) ([]Record, int64, error)
	// Migrate moves the account to sync_version 2 (idempotent).
	Migrate(ctx context.Context, userID string) error
}
