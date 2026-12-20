package main

import (
	"fmt"
	"net/http/httptest"
	"os"
	"os/exec"
	"sync"
	"syscall"
	"testing"
	"time"
)

func serveRange(s *share, ip, block string) *httptest.ResponseRecorder {
	r := httptest.NewRequest("GET", "http://"+s.host+s.packagePath(ip), nil)
	r.RemoteAddr = ip + ":5555"
	if block != "" {
		r.Header.Set("Range", block)
	}
	w := httptest.NewRecorder()
	s.ServeHTTP(w, r)
	return w
}
func TestPartialTransferIsolation(t *testing.T) {
	s := fixture(t)
	s.events = &session{Stage: openedPage}
	for i, req := range []struct {
		client, block string
		stage         int
	}{
		{"127.0.0.1", "bytes=5-9", requestedFile},
		{"127.0.0.2", "bytes=0-4", requestedFile},
		{"127.0.0.1", "bytes=5-9", requestedFile},
		{"127.0.0.1", "bytes=0-2", requestedFile},
		{"127.0.0.1", "bytes=2-3", requestedFile},
		{"127.0.0.1", "bytes=4-5", sentFile},
	} {
		w := serveRange(s, req.client, req.block)
		if w.Code != 206 || s.events.Clients[req.client] != req.stage {
			t.Fatalf("reply %d %d stages %v", i, w.Code, s.events.Clients)
		}
		if s.events.Stage != requestedFile {
			t.Fatal("one partial client must keep the overall session incomplete")
		}
	}
}
func TestParallelPartialRequests(t *testing.T) {
	s := fixture(t)
	s.events = &session{Stage: openedPage}
	var wg sync.WaitGroup
	for n := 0; n < 40; n++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			w := serveRange(s, "127.0.0.1", fmt.Sprintf("bytes=%d-%d", idx, idx))
			if w.Code != 206 || w.Body.String() != fmt.Sprint(idx) {
				t.Errorf("range %d failed", idx)
			}
		}(n % 10)
	}
	wg.Wait()
	if s.events.Stage != sentFile {
		t.Fatal(s.events.Stage)
	}
}
func TestChangedAfterLaunch(t *testing.T) {
	s := fixture(t)
	s.watch = monitor(s.file)
	if s.watch == nil {
		t.Fatal("watch unavailable")
	}
	defer syscall.Close(s.watch.queue)
	p := s.file.Name()
	time.Sleep(10 * time.Millisecond)
	if err := exec.Command("/usr/bin/xattr", "-w", "local.unfairplay.test", "abc", p).Run(); err != nil {
		t.Fatal(err)
	}
	now, _ := s.file.Stat()
	if fullStamp(now) == fullStamp(s.info) {
		t.Fatal("test requires ctime drift")
	}
	if w := serveRange(s, "127.0.0.1", ""); w.Code != 200 {
		t.Fatal(w.Code)
	}
	wr, err := os.OpenFile(p, os.O_WRONLY, 0)
	if err != nil {
		t.Fatal(err)
	}
	_, err = wr.WriteAt([]byte("abcdefghij"), 0)
	if err != nil {
		t.Fatal(err)
	}
	wr.Close()
	if err = os.Chtimes(p, s.info.ModTime(), s.info.ModTime()); err != nil {
		t.Fatal(err)
	}
	now, _ = s.file.Stat()
	if stamp(now) != stamp(s.info) {
		t.Fatal("test timestamps were not restored")
	}
	for i := 0; i < 2; i++ {
		if w := serveRange(s, "127.0.0.1", ""); w.Code != 410 {
			t.Fatal(w.Code)
		}
	}
	if _, err = s.ReadAt(make([]byte, 5), 0); err == nil {
		t.Fatal("read from modified file")
	}
}
func TestExpiredLinkAndShortWrite(t *testing.T) {
	s := fixture(t)
	s.events = &session{Expires: time.Now().Unix() - 1}
	if w := serveRange(s, "127.0.0.1", ""); w.Code != 410 {
		t.Fatal(w.Code)
	}
	if _, err := s.ReadAt(make([]byte, 10), 0); err == nil {
		t.Fatal("expired read")
	}
	tr := &transfer{status: 200, count: 10, failed: true, send: true}
	if s.delivery.complete("a", tr, 10) {
		t.Fatal("write failed but reported success")
	}
}

func TestSecondClientAfterCompletion(t *testing.T) {
	s := fixture(t)
	s.events = &session{Stage: waiting}
	a, b := "127.0.0.1", "127.0.0.2"
	serveRange(s, a, "")
	if s.events.Stage != sentFile {
		t.Fatal("first client incomplete")
	}
	r := httptest.NewRequest("GET", "http://"+s.host+s.prefix, nil)
	r.RemoteAddr = b + ":1234"
	s.ServeHTTP(httptest.NewRecorder(), r)
	if s.events.Stage != openedPage || s.events.Clients[a] != sentFile || s.events.Clients[b] != openedPage {
		t.Fatal(s.events.Clients)
	}
	serveRange(s, b, "bytes=0-1")
	serveRange(s, a, "")
	if s.events.Stage != requestedFile || s.events.Clients[b] != requestedFile {
		t.Fatal(s.events.Clients)
	}
	serveRange(s, b, "bytes=2-9")
	if s.events.Stage != sentFile || s.events.Clients[b] != sentFile {
		t.Fatal(s.events.Clients)
	}
}

func TestClientLimitNeverClaimsAllSent(t *testing.T) {
	s := &session{}
	for i := 1; i <= maxClients+1; i++ {
		s.advance(fmt.Sprintf("127.0.0.%d", i), sentFile)
	}
	if !s.Overflow || len(s.Clients) != maxClients || s.Stage == sentFile {
		t.Fatal("untracked clients reported complete")
	}
}

func TestInvalidationIsTerminal(t *testing.T) {
	s := fixture(t)
	s.events = &session{Link: "local test", Stage: waiting}
	serveRange(s, "127.0.0.1", "")
	name := s.file.Name()
	if err := os.Rename(name, name+".old"); err != nil {
		t.Fatal(err)
	}
	if w := serveRange(s, "127.0.0.1", ""); w.Code != 410 {
		t.Fatal(w.Code)
	}
	if err := os.Rename(name+".old", name); err != nil {
		t.Fatal(err)
	}
	s.events.advance("127.0.0.2", sentFile)
	if s.events.Failure == "" || s.events.Link != "" || s.events.Stage != 0 || len(s.events.Clients) != 0 {
		t.Fatal("stale QR event")
	}
	if w := serveRange(s, "127.0.0.1", ""); w.Code != 410 {
		t.Fatal(w.Code)
	}
	if _, err := s.ReadAt(make([]byte, 1), 0); err == nil {
		t.Fatal("read after revocation")
	}
}
