package main

import (
	"bytes"
	"io"
	"net"
	"net/http/httptest"
	"os"
	"strings"
	"testing"
)

func fixture(t *testing.T) *share {
	t.Helper()
	path := t.TempDir() + "/测试<&>.ipa"
	if err := os.WriteFile(path, []byte("0123456789"), 0600); err != nil {
		t.Fatal(err)
	}
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { f.Close() })
	info, _ := f.Stat()
	_, network, _ := net.ParseCIDR("127.0.0.0/8")
	return &share{file: f, info: info, network: network, host: "127.0.0.1:5283", prefix: "/secret/",
		app: &metadata{"org.example.app", "1.0", "测试<&>"}, assetKey: bytes.Repeat([]byte{7}, 32)}
}
func TestInstallationRoutes(t *testing.T) {
	s := fixture(t)
	asset := s.packagePath("127.0.0.1")
	for _, c := range []struct {
		method, path, host, ip, rng string
		code                        int
		body                        string
	}{
		{"GET", asset, "", "", "", 200, "0123456789"},
		{"GET", asset, "", "", "bytes=1-3", 206, "123"},
		{"HEAD", asset, "", "", "", 200, ""},
		{"GET", "/secret/", "", "", "", 200, "测试&lt;&amp;&gt;"},
		{"GET", "/secret/file.ipa", "", "", "", 404, ""},
		{"HEAD", "/secret/file.ipa", "", "", "", 404, ""},
		{"GET", "/secret/%66ile.ipa", "", "", "", 404, ""},
		{"GET", "/secret/manifest.plist?x=1", "", "", "", 404, ""},
		{"GET", "/secret/../file.ipa", "", "", "", 404, ""},
		{"GET", "/abc/file.ipa", "", "", "", 404, ""},
		{"GET", asset, "evil.test", "", "", 404, ""},
		{"GET", asset, "", "10.0.0.3", "", 404, ""},
		{"GET", "/secret/manifest.plist", "", "", "", 404, ""},
		{"GET", "/secret/install.ipa", "", "", "", 404, ""},
		{"POST", asset, "", "", "", 405, ""},
	} {
		r := httptest.NewRequest(c.method, "http://"+s.host+c.path, nil)
		r.RemoteAddr = "127.0.0.1:5234"
		if c.host != "" {
			r.Host = c.host
		}
		if c.ip != "" {
			r.RemoteAddr = c.ip + ":6666"
		}
		if c.rng != "" {
			r.Header.Set("Range", c.rng)
		}
		w := httptest.NewRecorder()
		s.ServeHTTP(w, r)
		if w.Code != c.code || !strings.Contains(w.Body.String(), c.body) || strings.Contains(w.Body.String(), "<script") || c.method == "HEAD" && c.code == 200 && w.Body.Len() != 0 {
			t.Fatalf("%+v %v %s", c, w.Code, w.Body)
		}
	}
	if err := os.Rename(s.file.Name(), s.file.Name()+".old"); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(s.file.Name(), []byte("replacement"), 0600); err != nil {
		t.Fatal(err)
	}
	r := httptest.NewRequest("GET", "http://"+s.host+asset, nil)
	r.RemoteAddr = "127.0.0.1:5555"
	w := httptest.NewRecorder()
	s.ServeHTTP(w, r)
	if w.Code != 410 {
		t.Fatal(w.Code)
	}
}

func TestTransferEvents(t *testing.T) {
	s := fixture(t)
	s.events = &session{Stage: openedPage}
	for _, test := range []struct {
		method, rng   string
		status, stage int
	}{
		{"HEAD", "", 200, openedPage},
		{"GET", "bytes=500-", 416, openedPage},
		{"GET", "bytes=0-3", 206, requestedFile},
		{"GET", "", 200, sentFile},
	} {
		r := httptest.NewRequest(test.method, "http://"+s.host+s.packagePath("127.0.0.1"), nil)
		r.RemoteAddr = "127.0.0.1:4321"
		if test.rng != "" {
			r.Header.Set("Range", test.rng)
		}
		w := httptest.NewRecorder()
		s.ServeHTTP(w, r)
		if w.Code != test.status || s.events.Stage != test.stage || w.Header().Get("Content-Disposition") != "" {
			t.Fatal(test, w.Code, s.events.Stage)
		}
	}
}

func TestRetiredEndpointsOverHTTP(t *testing.T) {
	s := fixture(t)
	srv := httptest.NewUnstartedServer(s)
	s.host = srv.Listener.Addr().String()
	srv.Start()
	defer srv.Close()
	for _, endpoint := range []string{"file.ipa", "manifest.plist", "install.ipa"} {
		response, err := srv.Client().Head(srv.URL + s.prefix + endpoint)
		if err != nil {
			t.Fatal(err)
		}
		b, err := io.ReadAll(response.Body)
		response.Body.Close()
		if err != nil || len(b) != 0 || response.StatusCode != 404 {
			t.Fatal(endpoint, response.StatusCode, err)
		}
	}
}
