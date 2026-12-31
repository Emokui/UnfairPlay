package keychain

import (
	"bytes"
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

func TestLoginWaitsForIdentityApproval(t *testing.T) {
	dir, ring := t.TempDir(), newSessionTestKeychain()
	s := NewSession(context.Background(), dir, "profile", ring).(*session)
	path := filepath.Join(dir, sessionFilename)
	begin := func(value string) {
		t.Helper()
		if err := s.BeginLogin(); err != nil {
			t.Fatal(err)
		}
		if err := s.Set("account", []byte(value)); err != nil {
			t.Fatal(err)
		}
		if err := s.Set("state", []byte(value)); err != nil {
			t.Fatal(err)
		}
		if got, err := s.Get("account"); err != nil || string(got) != value {
			t.Fatal("pending login cannot read its own changes", err)
		}
	}
	begin("duplicate")
	if _, err := os.Stat(path); !os.IsNotExist(err) || len(ring.sets) != 0 {
		t.Fatal("staged login wrote credentials before approval")
	}
	if err := s.FinishLogin(false); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(path); !os.IsNotExist(err) {
		t.Fatal("rejected first login left session")
	}
	begin("old")
	if err := s.FinishLogin(true); err != nil {
		t.Fatal(err)
	}
	if _, err := s.Get("account"); err != nil {
		t.Fatal(err)
	}
	before, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	begin("rejected")
	if err := s.FinishLogin(false); err != nil {
		t.Fatal(err)
	}
	if after, err := os.ReadFile(path); err != nil || !bytes.Equal(after, before) {
		t.Fatal("rejected reauthentication altered prior session")
	}
	begin("stale")
	other := NewSession(context.Background(), dir, "profile", ring)
	if err := other.Set("account", []byte("concurrent")); err != nil {
		t.Fatal(err)
	}
	if err := s.FinishLogin(true); err == nil {
		t.Fatal("overwrote concurrent credential update")
	}
	if got, err := other.Get("account"); err != nil || string(got) != "concurrent" {
		t.Fatal(err, string(got))
	}
	begin("revoked")
	if err := os.Remove(path); err != nil {
		t.Fatal(err)
	}
	if err := s.FinishLogin(true); err == nil {
		t.Fatal("restored a revoked session")
	}
}

func TestOldPasswordRemovedOnRead(t *testing.T) {
	dir, ring := t.TempDir(), newSessionTestKeychain()
	s := NewSession(context.Background(), dir, "profile", ring).(*session)
	legacy := []byte("{\"password\":\"fixture\",\"passwordToken\":\"kept\",\"other\":7}")
	if err := s.Set("account", legacy); err != nil {
		t.Fatal(err)
	}
	if _, err := s.Get("account"); err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(filepath.Join(dir, sessionFilename))
	if err != nil {
		t.Fatal(err)
	}
	data, err := s.decode(raw)
	if err != nil {
		t.Fatal(err)
	}
	var fields map[string]any
	if err := json.Unmarshal(data.Values["account"], &fields); err != nil {
		t.Fatal(err)
	}
	if fields["password"] != nil || fields["passwordToken"] != "kept" || fields["other"] != float64(7) {
		t.Fatal("bad migration")
	}
}
