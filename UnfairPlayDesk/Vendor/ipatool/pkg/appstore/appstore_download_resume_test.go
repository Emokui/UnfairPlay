package appstore

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"

	"github.com/majd/ipatool/v2/internal/progress"
	"github.com/majd/ipatool/v2/pkg/util/operatingsystem"
	"github.com/schollz/progressbar/v3"
)

func TestDownloadFileResumesWithAndWithoutProgress(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if got := r.Header.Get("Range"); got != "bytes=7-" {
			t.Errorf("range = %q", got)
		}

		w.Header().Set("Content-Range", "bytes 7-14/15")
		w.WriteHeader(http.StatusPartialContent)
		_, _ = io.WriteString(w, "download")
	}))
	defer server.Close()

	for _, interactive := range []bool{false, true} {
		t.Run(map[bool]string{false: "non-interactive", true: "interactive"}[interactive], func(t *testing.T) {
			path := filepath.Join(t.TempDir(), "app.tmp")
			if err := os.WriteFile(path, []byte("partial"), 0600); err != nil {
				t.Fatal(err)
			}

			store := &appstore{httpClient: newDownloadTestClient(), os: operatingsystem.New()}

			var bar *progressbar.ProgressBar
			if interactive {
				bar = progressbar.NewOptions64(15, progressbar.OptionSetWriter(io.Discard))
			}

			var counts [][2]int64
			ctx := progress.WithCounts(t.Context(), func(phase, _ string, done, total int64) {
				if phase != "download" {
					t.Fatal(phase)
				}
				counts = append(counts, [2]int64{done, total})
			})
			if err := store.downloadFile(ctx, server.URL, path, bar); err != nil {
				t.Fatal(err)
			}
			if len(counts) < 2 || counts[0] != [2]int64{7, 15} || counts[len(counts)-1] != [2]int64{15, 15} {
				t.Fatalf("unexpected resumed progress %v", counts)
			}

			data, err := os.ReadFile(path)
			if err != nil {
				t.Fatal(err)
			}

			if string(data) != "partialdownload" {
				t.Fatalf("download = %q", data)
			}
		})
	}
}

func TestDownloadFileValidatesResumeResponses(t *testing.T) {
	for _, test := range []struct {
		name        string
		status      int
		rangeHeader string
		body        string
		want        string
		wantError   bool
		chunked     bool
	}{
		{name: "range ignored", status: http.StatusOK, body: "new", want: "new"},
		{name: "already complete", status: http.StatusRequestedRangeNotSatisfiable, rangeHeader: "bytes */7", body: "error page", want: "partial"},
		{name: "stale oversized partial", status: http.StatusRequestedRangeNotSatisfiable, rangeHeader: "bytes */3", body: "error page", want: "partial", wantError: true},
		{name: "incomplete rejected partial", status: http.StatusRequestedRangeNotSatisfiable, rangeHeader: "bytes */15", want: "partial", wantError: true},
		{name: "malformed unsatisfied range", status: http.StatusRequestedRangeNotSatisfiable, rangeHeader: "7", want: "partial", wantError: true},
		{name: "http error", status: http.StatusForbidden, body: "error page", want: "partial", wantError: true},
		{name: "wrong offset", status: http.StatusPartialContent, rangeHeader: "bytes 0-7/15", body: "download", want: "partial", wantError: true},
		{name: "missing range", status: http.StatusPartialContent, body: "download", want: "partial", wantError: true},
		{name: "malformed range", status: http.StatusPartialContent, rangeHeader: "bytes 7-x/15", body: "download", want: "partial", wantError: true},
		{name: "invalid total", status: http.StatusPartialContent, rangeHeader: "bytes 7-14/14", body: "download", want: "partial", wantError: true},
		{name: "length mismatch", status: http.StatusPartialContent, rangeHeader: "bytes 7-14/15", body: "bad", want: "partial", wantError: true},
		{name: "truncated chunked response", status: http.StatusPartialContent, rangeHeader: "bytes 7-14/15", body: "dow", want: "partialdownload", chunked: true},
	} {
		for _, interactive := range []bool{false, true} {
			t.Run(test.name+map[bool]string{false: "/non-interactive", true: "/interactive"}[interactive], func(t *testing.T) {
				path := filepath.Join(t.TempDir(), "app.tmp")
				if err := os.WriteFile(path, []byte("partial"), 0600); err != nil {
					t.Fatal(err)
				}

				var requests atomic.Int32
				server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					attempt := requests.Add(1)
					if test.chunked && attempt == 2 {
						if got := r.Header.Get("Range"); got != "bytes=10-" {
							t.Errorf("resumed range = %q, want bytes=10-", got)
						}
						w.Header().Set("Content-Range", "bytes 10-14/15")
						w.WriteHeader(http.StatusPartialContent)
						_, _ = io.WriteString(w, "nload")
						return
					}
					if got := r.Header.Get("Range"); got != "bytes=7-" {
						t.Errorf("initial range = %q, want bytes=7-", got)
					}

					if test.rangeHeader != "" {
						w.Header().Set("Content-Range", test.rangeHeader)
					}

					w.WriteHeader(test.status)

					if test.chunked {
						w.(http.Flusher).Flush()
					}

					_, _ = io.WriteString(w, test.body)
				}))
				defer server.Close()

				store := &appstore{httpClient: newDownloadTestClient(), os: operatingsystem.New()}

				var progress *progressbar.ProgressBar
				if interactive {
					progress = progressbar.NewOptions64(1, progressbar.OptionSetWriter(io.Discard))
				}

				err := store.downloadFile(context.Background(), server.URL, path, progress)
				if (err != nil) != test.wantError {
					t.Fatalf("download error = %v", err)
				}
				wantRequests := int32(1)
				if test.chunked {
					wantRequests = 2
				}
				if got := requests.Load(); got != wantRequests {
					t.Fatalf("requests = %d, want %d", got, wantRequests)
				}

				data, err := os.ReadFile(path)
				if err != nil {
					t.Fatal(err)
				}

				if string(data) != test.want {
					t.Fatalf("file = %q, want %q", data, test.want)
				}
			})
		}
	}
}

func TestDownloadUnknownLengthProgress(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		w.WriteHeader(http.StatusOK)
		w.(http.Flusher).Flush()
		_, _ = io.WriteString(w, "example")
	}))
	defer server.Close()
	store := &appstore{httpClient: newDownloadTestClient(), os: operatingsystem.New()}
	var counts [][2]int64
	ctx := progress.WithCounts(t.Context(), func(_, _ string, done, total int64) { counts = append(counts, [2]int64{done, total}) })
	if err := store.downloadFile(ctx, server.URL, filepath.Join(t.TempDir(), "download.tmp"), nil); err != nil {
		t.Fatal(err)
	}
	if len(counts) < 2 || counts[0] != [2]int64{0, -1} || counts[len(counts)-1] != [2]int64{7, 7} {
		t.Fatal(counts)
	}
}
