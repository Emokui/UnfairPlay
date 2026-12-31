package keychain

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
)

// Scrub old profile sessions on first use, preserving unknown account fields.
func stripAccountPassword(data *sessionData) bool {
	var fields map[string]json.RawMessage
	if json.Unmarshal(data.Values["account"], &fields) != nil || fields["password"] == nil {
		return false
	}
	delete(fields, "password")
	clean, err := json.Marshal(fields)
	if err != nil {
		return false
	}
	data.Values["account"] = clean
	return true
}

// Login changes stay in this process until the desktop has bound the returned
// identity. An interrupted command cannot leave a new credential on disk.
type LoginSession interface {
	BeginLogin() error
	FinishLogin(commit bool) error
}

func (s *session) BeginLogin() error {
	return s.locked(func() error {
		if s.pending != nil {
			return errors.New("login already in progress")
		}
		data, err := s.load(false)
		if err != nil {
			return err
		}
		info, err := os.Lstat(filepath.Join(s.directory, sessionFilename))
		if err != nil && !os.IsNotExist(err) {
			return err
		}
		s.original, s.pending = info, &data
		return nil
	})
}

func (s *session) FinishLogin(commit bool) error {
	return s.locked(func() error {
		data, original := s.pending, s.original
		s.pending, s.original = nil, nil
		if !commit {
			return nil
		}
		if data == nil || len(data.Values["account"]) == 0 {
			return errors.New("no pending account")
		}
		// Do not overwrite a revoke or a newer session from another CLI process.
		now, err := os.Lstat(filepath.Join(s.directory, sessionFilename))
		if err != nil && !os.IsNotExist(err) {
			return err
		}
		if (original == nil) != (now == nil) || (now != nil && (!os.SameFile(original, now) ||
			!original.ModTime().Equal(now.ModTime()) || original.Size() != now.Size())) {
			return errors.New("account session changed during login")
		}
		if err := s.loadMaster(original == nil); err != nil {
			return err
		}
		stripAccountPassword(data)
		if err := s.save(*data); err != nil {
			return err
		}
		s.loaded = true
		return nil
	})
}
