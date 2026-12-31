package main

import (
	"archive/zip"
	"bytes"
	"encoding/json"
	"errors"
	"howett.net/plist"
	"html"
	"net"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestAccountNotice(t *testing.T) {
	for _, tc := range []struct{ field, want string }{
		{"", ""}, {"itemName", ""}, {"apple-id", "present"}, {"userName", "present"}, {"broken", "unknown"},
	} {
		var blob bytes.Buffer
		writer := zip.NewWriter(&blob)
		if tc.field != "" {
			entry, err := writer.Create("iTunesMetadata.plist")
			if err != nil {
				t.Fatal(err)
			}
			data, err := plist.Marshal(map[string]string{tc.field: "fictional@example.invalid"}, plist.BinaryFormat)
			if err != nil {
				t.Fatal(err)
			}
			if tc.field == "broken" {
				data = []byte("invalid data")
			}
			if _, err := entry.Write(data); err != nil {
				t.Fatal(err)
			}
		}
		if err := writer.Close(); err != nil {
			t.Fatal(err)
		}
		if got := accountNotice(bytes.NewReader(blob.Bytes()), int64(blob.Len())); got != tc.want {
			t.Errorf("field %q notice %q, want %q", tc.field, got, tc.want)
		}
	}
}

func TestNestedAccountNotice(t *testing.T) {
	var deep any = "value"
	for i := 0; i < 26; i++ {
		deep = []any{deep}
	}
	for _, format := range []int{plist.BinaryFormat, plist.XMLFormat} {
		for _, tc := range []struct {
			value any
			want  string
		}{
			{map[string]any{"accountInfo": map[string]any{"Apple-ID": "user@example.invalid"}}, "present"},
			{map[string]any{"accountInfo": map[string]any{"email": "user@example.invalid"}}, "present"},
			{map[string]any{"accountInfo": map[string]any{"accountName": "user@example.invalid"}}, "present"},
			{map[string]any{"accountInfo": map[string]any{"dsPersonId": 987654}}, "present"},
			{map[string]any{"accountInfo": map[string]any{"apple_id": "user@example.invalid"}}, "present"},
			{map[string]any{"accountInfo": map[string]any{"opaqueToken": "non-empty-unknown"}}, "unknown"},
			{map[string]any{"accountInfo": map[string]any{}}, ""},
			{map[string]any{"itemName": "Demo App", "softwareVersionBundleId": "org.example.demo", "copyright": "© 2026 support@example.invalid"}, ""},
			{[]any{"ok", map[string]any{"appleID": "user@example.invalid"}}, "present"},
			{map[string]any{"items": []any{map[string]any{" DSID ": 1234}}}, "present"},
			{[]any{"ok", map[string]any{"name": "app"}}, ""},
			{deep, "unknown"},
		} {
			var blob bytes.Buffer
			data, err := plist.Marshal(map[string]any{"container": tc.value}, format)
			if err != nil {
				t.Fatal(err)
			}
			writer := zip.NewWriter(&blob)
			entry, err := writer.Create("iTunesMetadata.plist")
			if err != nil {
				t.Fatal(err)
			}
			if _, err := entry.Write(data); err != nil {
				t.Fatal(err)
			}
			if err := writer.Close(); err != nil {
				t.Fatal(err)
			}
			if got := accountNotice(bytes.NewReader(blob.Bytes()), int64(blob.Len())); got != tc.want {
				t.Fatalf("format %d notice %q, want %q", format, got, tc.want)
			}
		}
	}
	if got := classifyAccountFields(map[string]any{"items": make([]any, 8193)}); got != "unknown" {
		t.Fatalf("node budget returned %q", got)
	}
}

func TestExternalMetadataBlocksShareBeforeConsent(t *testing.T) {
	writeIPA := func(meta map[string]any, format int) (string, string) {
		t.Helper()
		var blob bytes.Buffer
		z := zip.NewWriter(&blob)
		infoBytes, err := plist.Marshal(map[string]string{
			"CFBundleIdentifier":  "org.example.external",
			"CFBundleDisplayName": "External Demo",
			"CFBundleVersion":     "1.0",
			"CFBundleExecutable":  "Demo",
			"CFBundlePackageType": "APPL",
			"DTPlatformName":      "iphoneos",
		}, plist.BinaryFormat)
		if err != nil {
			t.Fatal(err)
		}
		infoEntry, _ := z.Create("Payload/Demo.app/Info.plist")
		_, _ = infoEntry.Write(infoBytes)
		sigEntry, _ := z.Create("Payload/Demo.app/_CodeSignature/CodeResources")
		_, _ = sigEntry.Write([]byte("signed-fixture"))
		if meta != nil {
			metaBytes, err := plist.Marshal(meta, format)
			if err != nil {
				t.Fatal(err)
			}
			metaEntry, _ := z.Create("iTunesMetadata.plist")
			_, _ = metaEntry.Write(metaBytes)
		}
		if err := z.Close(); err != nil {
			t.Fatal(err)
		}
		path := filepath.Join(t.TempDir(), "fixture.ipa")
		if err := os.WriteFile(path, blob.Bytes(), 0600); err != nil {
			t.Fatal(err)
		}
		fi, err := os.Stat(path)
		if err != nil {
			t.Fatal(err)
		}
		return path, fullStamp(fi)
	}

	_, network, _ := net.ParseCIDR("192.168.1.0/24")
	ip := net.ParseIP("192.168.1.20")
	sentinelListenErr := errors.New("reached listener stage")

	for _, format := range []int{plist.XMLFormat, plist.BinaryFormat} {
		for _, tc := range []struct {
			name     string
			meta     map[string]any
			wantRisk string
		}{
			{"email", map[string]any{"accountInfo": map[string]any{"email": "user@example.invalid"}}, "present"},
			{"accountName", map[string]any{"accountInfo": map[string]any{"accountName": "user@example.invalid"}}, "present"},
			{"dsPersonId", map[string]any{"accountInfo": map[string]any{"dsPersonId": "100200"}}, "present"},
			{"apple_id", map[string]any{"accountInfo": map[string]any{"apple_id": "user@example.invalid"}}, "present"},
			{"opaqueAccountContainer", map[string]any{"accountInfo": map[string]any{"customBlob": "opaque"}}, "unknown"},
			{"publicMetadata", map[string]any{"itemName": "Public App", "genre": "Utilities", "softwareVersionBundleId": "org.example.external"}, ""},
		} {
			path, expectedStamp := writeIPA(tc.meta, format)
			var out bytes.Buffer
			listened := false
			err := startShare(ip, network, path, expectedStamp, "", &out, func(string, string) (net.Listener, error) {
				listened = true
				return nil, sentinelListenErr
			})
			if tc.wantRisk != "" {
				if err != nil {
					t.Fatalf("%s format %d unexpected error: %v", tc.name, format, err)
				}
				if listened || strings.Contains(out.String(), "link") || strings.Contains(out.String(), "user@example.invalid") {
					t.Fatalf("%s format %d leaked link or listener before consent: listened=%v out=%s", tc.name, format, listened, out.String())
				}
				var reply map[string]string
				if err := json.Unmarshal(out.Bytes(), &reply); err != nil || reply["privacy"] != tc.wantRisk {
					t.Fatalf("%s format %d got reply %v (err %v), want privacy=%q", tc.name, format, reply, err, tc.wantRisk)
				}
				// Once exact file stamp consent is supplied, sharing proceeds to listener creation.
				out.Reset()
				err = startShare(ip, network, path, expectedStamp, expectedStamp, &out, func(string, string) (net.Listener, error) {
					listened = true
					return nil, sentinelListenErr
				})
				if !listened || err == nil {
					t.Fatalf("%s format %d did not proceed after matching consent: listened=%v err=%v", tc.name, format, listened, err)
				}
			} else {
				if !listened || err == nil {
					t.Fatalf("public metadata format %d should pass without consent prompt: listened=%v out=%s err=%v", format, listened, out.String(), err)
				}
			}
		}
	}
}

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
