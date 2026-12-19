package assets

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"
)

type rangeTransport func(*http.Request) (*http.Response, error)

func (f rangeTransport) RoundTrip(req *http.Request) (*http.Response, error) { return f(req) }

func partResponse(req *http.Request, source []byte) *http.Response {
	var lo, hi int
	if _, err := fmt.Sscanf(req.Header.Get("Range"), "bytes=%d-%d", &lo, &hi); err != nil {
		panic(err)
	}
	header := make(http.Header)
	header.Set("Content-Range", fmt.Sprintf("bytes %d-%d/%d", lo, hi, len(source)))
	return &http.Response{StatusCode: 206, ContentLength: int64(hi - lo + 1), Header: header, Body: io.NopCloser(bytes.NewReader(source[lo : hi+1]))}
}

func TestRangeHandshakeAndShortBody(t *testing.T) {
	data := []byte("abcdef")
	var spans []string
	client := &http.Client{Transport: rangeTransport(func(req *http.Request) (*http.Response, error) {
		spans = append(spans, req.Header.Get("Range"))
		if len(spans) == 1 {
			return nil, errors.New("net/http: TLS handshake timeout")
		}
		res := partResponse(req, data)
		if len(spans) == 3 {
			res.Body = io.NopCloser(bytes.NewReader(data[:2]))
		}
		return res, nil
	})}
	r, err := openRemoteFile(t.Context(), client)
	if err != nil {
		t.Fatal(err)
	}
	buf := make([]byte, len(data))
	if n, err := r.ReadAt(buf, 0); err != nil || n != len(data) || !bytes.Equal(buf, data) {
		t.Fatalf("resume: %d %q %v", n, buf, err)
	}
	if fmt.Sprint(spans) != "[bytes=0-0 bytes=0-0 bytes=0-5 bytes=2-5]" {
		t.Fatal(spans)
	}
}

func TestRangeCancelAndRejectMismatch(t *testing.T) {
	ctx, cancel := context.WithCancel(t.Context())
	defer cancel()
	var calls int
	client := &http.Client{Transport: rangeTransport(func(req *http.Request) (*http.Response, error) {
		calls++
		if calls == 1 {
			res := partResponse(req, []byte("x"))
			res.Header.Set("Content-Range", "bytes 1-1/2")
			return res, nil
		}
		return &http.Response{StatusCode: 503, Body: http.NoBody}, nil
	})}
	if _, err := openRemoteFile(ctx, client); err == nil || calls != 1 {
		t.Fatal("mismatched range accepted or retried")
	}
	ctx = WithProgress(ctx, func(string) { cancel() })
	if _, err := openRemoteFile(ctx, client); !errors.Is(err, context.Canceled) || calls != 2 {
		t.Fatalf("cancel: %v calls %d", err, calls)
	}
}

func TestAdaptiveRanges(t *testing.T) {
	data := make([]byte, 4<<20)
	var spans []string
	client := &http.Client{Transport: rangeTransport(func(req *http.Request) (*http.Response, error) {
		spans = append(spans, req.Header.Get("Range"))
		return partResponse(req, data), nil
	})}
	r, err := openRemoteFile(t.Context(), client)
	if err != nil {
		t.Fatal(err)
	}
	for i := range 15 {
		if _, err := r.ReadAt(make([]byte, 128<<10), int64(i*128<<10)); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := r.ReadAt(make([]byte, 8), 3<<20); err != nil {
		t.Fatal(err)
	}
	if fmt.Sprint(spans) != "[bytes=0-0 bytes=0-131071 bytes=131072-393215 bytes=393216-917503 bytes=917504-1966079 bytes=3145728-3145735]" {
		t.Fatal(spans)
	}
}

func TestConcurrentRangesAndRestart(t *testing.T) {
	source := make([]byte, 3*remoteMaxChunk+65000)
	for i := range source {
		source[i] = byte(i % 251)
	}
	var calls, running, peak atomic.Int32
	gate := make(chan struct{})
	client := &http.Client{Transport: rangeTransport(func(req *http.Request) (*http.Response, error) {
		n := running.Add(1)
		defer running.Add(-1)
		for prior := peak.Load(); n > prior && !peak.CompareAndSwap(prior, n); prior = peak.Load() {
		}
		if calls.Add(1) == 2 {
			close(gate)
		}
		select {
		case <-gate:
		case <-time.After(3 * time.Second):
			return nil, errors.New("no concurrency")
		}
		return partResponse(req, source), nil
	})}
	path := filepath.Join(t.TempDir(), "ranges")
	for pass := range 3 {
		journal, err := openJournalFile(path, partsJournalLimit, remoteMaxChunk)
		if err != nil {
			t.Fatal(err)
		}
		r := &remoteFile{ctx: t.Context(), url: "https://example.test/asset", client: client, size: int64(len(source)), parts: journal}
		buf := make([]byte, len(source))
		if n, err := r.ReadAt(buf, 0); err != nil || n != len(source) || !bytes.Equal(source, buf) {
			t.Fatalf("pass %d: %d %v", pass, n, err)
		}
		if pass == 0 {
			// Simulate process termination while writing the next record.
			if _, err := journal.file.WriteAt([]byte("torn"), journal.end); err != nil {
				t.Fatal(err)
			}
		} else if pass == 1 {
			if _, err := journal.file.WriteAt([]byte{source[0] ^ 0xff}, journal.records[rangeKey{0, remoteMaxChunk}].position); err != nil {
				t.Fatal(err)
			}
		}
		if err := journal.Close(); err != nil {
			t.Fatal(err)
		}
		if calls.Load() != []int32{4, 4, 5}[pass] || peak.Load() != 2 {
			t.Fatalf("pass %d requests %d peak %d", pass, calls.Load(), peak.Load())
		}
	}
}

func TestRangeJournalBoundAndSymlink(t *testing.T) {
	path := filepath.Join(t.TempDir(), "journal")
	journal, err := openJournalFile(path, rangeRecordHeader+4, remoteMaxChunk)
	if err != nil {
		t.Fatal(err)
	}
	journal.store([]byte("abcd"), 0)
	journal.store([]byte("efgh"), 4)
	if len(journal.records) != 1 {
		t.Fatal("exceeded limit")
	}
	journal.Close()
	if err := os.Symlink(path, path+"-link"); err != nil {
		t.Fatal(err)
	}
	if _, err := openJournalFile(path+"-link", partsJournalLimit, remoteMaxChunk); err == nil {
		t.Fatal("accepted symlink")
	}
}
