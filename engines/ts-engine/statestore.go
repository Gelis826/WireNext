package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"sync"

	"tailscale.com/ipn"
)

// VaultStateStore is a pure in-memory ipn.StateStore that never writes plaintext
// files to disk. On every state mutation it assigns a strictly monotonic seq
// under mutex and emits a JSON snapshot via onPersist so ArkTS can serialize
// HUKS AES-256-GCM persistence and drop any stale out-of-order writes.
// It distinguishes missing keys (first login) from corrupt/unreadable snapshots
// so existing node identity is never silently wiped on transient decode errors.
type VaultStateStore struct {
	mu        sync.RWMutex
	entries   map[ipn.StateKey][]byte
	loadErr   error
	seq       uint64
	onPersist func(seq uint64, snapshotJSON string)
}

func NewVaultStateStore(initialJSON string, onPersist func(seq uint64, snapshotJSON string)) *VaultStateStore {
	s := &VaultStateStore{
		entries:   make(map[ipn.StateKey][]byte),
		onPersist: onPersist,
	}
	if initialJSON != "" {
		var raw map[string]string
		if err := json.Unmarshal([]byte(initialJSON), &raw); err != nil {
			s.loadErr = fmt.Errorf("state store json decode failed: %w", err)
			return s
		}
		for k, b64 := range raw {
			b, err := base64.StdEncoding.DecodeString(b64)
			if err != nil {
				s.loadErr = fmt.Errorf("state store entry %q base64 decode failed: %w", k, err)
				return s
			}
			s.entries[ipn.StateKey(k)] = b
		}
	}
	return s
}

func (s *VaultStateStore) LoadError() error {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.loadErr
}

func (s *VaultStateStore) ReadState(id ipn.StateKey) ([]byte, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	v, ok := s.entries[id]
	if ok {
		return bytes.Clone(v), nil
	}
	if s.loadErr != nil {
		return nil, s.loadErr
	}
	return nil, ipn.ErrStateNotExist
}

func (s *VaultStateStore) WriteState(id ipn.StateKey, bs []byte) error {
	var snap string
	var seq uint64
	var cb func(uint64, string)
	s.mu.Lock()
	if s.loadErr != nil && len(s.entries) == 0 {
		err := s.loadErr
		s.mu.Unlock()
		return errors.New("refusing to overwrite unreadable state store: " + err.Error())
	}
	if bs == nil {
		delete(s.entries, id)
	} else {
		s.entries[id] = bytes.Clone(bs)
	}
	s.seq++
	seq = s.seq
	cb = s.onPersist
	if cb != nil {
		snap = s.exportLocked()
	}
	s.mu.Unlock()
	if cb != nil && snap != "" {
		cb(seq, snap)
	}
	return nil
}

func (s *VaultStateStore) ExportJSON() string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.exportLocked()
}

func (s *VaultStateStore) exportLocked() string {
	raw := make(map[string]string, len(s.entries))
	for k, v := range s.entries {
		raw[string(k)] = base64.StdEncoding.EncodeToString(v)
	}
	b, err := json.Marshal(raw)
	if err != nil {
		return ""
	}
	return string(b)
}
