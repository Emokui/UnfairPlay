package main

import (
	"archive/zip"
	"bytes"
	"howett.net/plist"
	"html"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
)

func TestQuickMetadata(t *testing.T) {
	for _, c := range []struct {
		platform   string
		signed, ok bool
	}{
		{"iphoneos", true, true}, {"iphonesimulator", true, false}, {"iphoneos", false, false}, {"appletvos", true, false},
	} {
		var src bytes.Buffer
		z := zip.NewWriter(&src)
		info, err := plist.Marshal(map[string]string{
			"CFBundleIdentifier": "org.example.demo", "CFBundleDisplayName": "演示 + & Demo", "CFBundleVersion": "18",
			"CFBundleExecutable": "Test", "CFBundlePackageType": "APPL", "DTPlatformName": c.platform,
		}, plist.BinaryFormat)
		if err != nil {
			t.Fatal(err)
		}
		entry, _ := z.Create("Payload/Demo.app/Info.plist")
		entry.Write(info)
		if c.signed {
			sig, _ := z.Create("Payload/Demo.app/_CodeSignature/CodeResources")
			sig.Write([]byte("placeholder for metadata tests only"))
		}
		if err = z.Close(); err != nil {
			t.Fatal(err)
		}
		m, err := inspectPackage(bytes.NewReader(src.Bytes()), int64(src.Len()))
		if (err == nil) != c.ok {
			t.Fatal(c, m, err)
		}
		if c.ok && (m.Title != "演示 + & Demo" || m.ID != "org.example.demo" || m.Version != "18") {
			t.Fatal(m)
		}

	}
}
func TestQuickLAN(t *testing.T) {
	s := fixture(t)
	s.app = &metadata{"org.example.demo", "3.1", "演示 + & Demo 🚲"}
	s.assetKey = bytes.Repeat([]byte{42}, 32)
	get := func(path, client, rng string, code int) string {
		r := httptest.NewRequest("GET", "http://"+s.host+path, nil)
		r.RemoteAddr = client + ":3100"
		if rng != "" {
			r.Header.Set("Range", rng)
		}
		w := httptest.NewRecorder()
		s.ServeHTTP(w, r)
		if w.Code != code {
			t.Fatalf("got %d for %s, expected %d", w.Code, path, code)
		}
		return w.Body.String()
	}
	const client = "127.0.0.1"
	body := get(s.prefix, client, "", 200)
	if strings.Count(body, "<a ") != 1 || !strings.Contains(body, "安装到 iPhone") || strings.Contains(body, "file.ipa") || strings.Contains(body, "下载") || strings.Contains(body, "manifest.plist") || strings.Contains(body, "<script") {
		t.Fatal("unexpected install page controls")
	}
	_, tail, ok := strings.Cut(html.UnescapeString(body), "itms-services://?")
	if !ok {
		t.Fatal("missing install URL")
	}
	query, _, _ := strings.Cut(tail, "\"")
	q, err := url.ParseQuery(query)
	if err != nil || q.Get("action") != "download-manifest" {
		t.Fatal(err, q)
	}
	provider, err := url.Parse(q.Get("url"))
	if err != nil || provider.Scheme != "https" || provider.Host != "api.palera.in" || provider.Path != "/genPlist" {
		t.Fatal(err, provider)
	}
	data := provider.Query()
	if len(data) != 4 || data.Get("name") != s.app.Title || data.Get("version") != s.app.Version || data.Get("bundleid") != s.app.ID {
		t.Fatal(data)
	}
	asset, err := url.Parse(data.Get("fetchurl"))
	if err != nil || asset.Host != s.host || asset.Scheme != "http" || strings.Contains(asset.Path, s.prefix) || strings.Contains(asset.Path, s.file.Name()) {
		t.Fatal(asset)
	}
	if get(asset.Path, client, "", 200) != "0123456789" || get(asset.Path, client, "bytes=1-4", 206) != "1234" {
		t.Fatal("payload")
	}
	get(asset.Path, "127.0.0.2", "", 404)
	get(asset.Path, "10.0.0.4", "", 404)
	get(s.prefix+"install.ipa", client, "", 404)
	get(s.prefix+"manifest.plist", client, "", 404)
	s.assetKey = bytes.Repeat([]byte{43}, 32)
	get(asset.Path, client, "", 404)
}
