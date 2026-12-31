package cmd

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/majd/ipatool/v2/pkg/appstore"
	"github.com/majd/ipatool/v2/pkg/keychain"
	"github.com/majd/ipatool/v2/pkg/log"
)

func TestIdentityConfirmationMatchesCurrentAttempt(t *testing.T) {
	old, stdin := dependencies, os.Stdin
	defer func() { dependencies, os.Stdin = old, stdin }()
	in, reply, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer in.Close()
	defer reply.Close()
	os.Stdin = in
	for _, approve := range []bool{false, true} {
		reader, writer, err := os.Pipe()
		if err != nil {
			t.Fatal(err)
		}
		dependencies = Dependencies{Logger: log.NewLogger(log.Args{Writer: writer})}
		result := make(chan error, 1)
		go func() {
			result <- confirmDesktopIdentity(appstore.Account{Email: "actual@example.invalid", Password: "do-not-send"})
		}()
		var event map[string]any
		if err := json.NewDecoder(reader).Decode(&event); err != nil {
			t.Fatal(err)
		}
		challenge, ok := event["loginReady"].(string)
		if !ok || len(challenge) < 16 || event["email"] != "actual@example.invalid" || event["password"] != nil {
			t.Fatal("unexpected login proposal")
		}
		if !approve {
			challenge = "unrelated"
		}
		if _, err := reply.WriteString("commit-" + challenge + "\n"); err != nil {
			t.Fatal(err)
		}
		if err := <-result; (err == nil) != approve {
			t.Fatalf("invalid approval result: %v", err)
		}
		reader.Close()
		writer.Close()
	}
}

type mockLoginSession struct {
	keychain.Keychain
	begun, committed, ended bool
	commitError             error
}

func (m *mockLoginSession) BeginLogin() error { m.begun = true; return nil }
func (m *mockLoginSession) FinishLogin(commit bool) error {
	if commit && m.commitError != nil {
		return m.commitError
	}
	m.committed, m.ended = commit, true
	return nil
}

type cookieLoginStore struct{ appstore.AppStore }

func (cookieLoginStore) Login(appstore.LoginInput) (appstore.LoginOutput, error) {
	u, _ := url.Parse("https://example.invalid/")
	dependencies.CookieJar.SetCookies(u, []*http.Cookie{{Name: "fixture", Value: "fake", Expires: time.Now().Add(time.Hour)}})
	return appstore.LoginOutput{Account: appstore.Account{Email: "actual@example.invalid"}}, dependencies.CookieJar.Save()
}

func TestDesktopCommitNotification(t *testing.T) {
	old, fd := dependencies, deskSessionFD
	defer func() { dependencies, deskSessionFD = old, fd }()
	deskSessionFD = 3
	for _, failure := range []string{"session", "cookie", "none"} {
		dir := t.TempDir()
		jar, err := openCookieJar(dir, true)
		if err != nil {
			t.Fatal(err)
		}
		session := &mockLoginSession{}
		if failure == "session" {
			session.commitError = errors.New("fixture commit failed")
		}
		var events bytes.Buffer
		dependencies = Dependencies{Keychain: session, CookieJar: jar, Logger: log.NewLogger(log.Args{Writer: &events})}
		_, err = guardedLogin(context.Background(), cookieLoginStore{}, "alias", "fixture", "", false, func(_ appstore.Account) error {
			if failure == "cookie" {
				return os.Mkdir(filepath.Join(dir, CookieJarFileName), 0700)
			}
			return nil
		})
		if (err != nil) != (failure != "none") {
			t.Fatalf("%s result: %v", failure, err)
		}
		reported := bytes.Contains(events.Bytes(), []byte(`"loginCommitted":true`))
		if reported != (failure != "session") {
			t.Fatalf("incorrect commit notification at %s", failure)
		}
	}
}

func TestDesktopLoginCommit(t *testing.T) {
	old, fd := dependencies, deskSessionFD
	defer func() { dependencies, deskSessionFD = old, fd }()
	deskSessionFD = 3
	for _, approve := range []bool{false, true} {
		dir := t.TempDir()
		store := &mockLoginSession{}
		jar, err := openCookieJar(dir, true)
		if err != nil {
			t.Fatal(err)
		}
		dependencies = Dependencies{Keychain: store, CookieJar: jar}
		path := filepath.Join(dir, CookieJarFileName)
		_, err = guardedLogin(context.Background(), cookieLoginStore{}, "alias", "fixture", "", false, func(acc appstore.Account) error {
			if !store.begun || store.ended || acc.Email != "actual@example.invalid" {
				t.Fatal("incorrect binding sequence")
			}
			if _, err := os.Stat(path); !os.IsNotExist(err) {
				t.Fatal("cookie saved before approval")
			}
			if !approve {
				return errors.New("identity rejected")
			}
			return nil
		})
		if (err == nil) != approve || !store.ended || store.committed != approve {
			t.Fatalf("approve %v, committed %v, err %v", approve, store.committed, err)
		}
		if err := jar.Save(); err != nil {
			t.Fatal(err)
		}
		if _, err := os.Stat(path); (err == nil) != approve {
			t.Fatalf("cookie persisted after decision %v: %v", approve, err)
		}
	}
}
