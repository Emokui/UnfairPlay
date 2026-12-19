package assets

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	remoteReadAttempts    = 5
	remoteParallelism     = 2
	remoteMaxChunk        = 2 << 20
	remoteMaxAhead        = 1 << 20
	restoreImageUserAgent = "Mozilla/5.0"
	remoteSmallReadSize   = 32 << 10
	remoteReadAheadSize   = 256 << 10
)

type remoteFile struct {
	ctx         context.Context
	client      *http.Client
	url         string
	size        int64
	mu          sync.Mutex
	cache       []byte
	cacheOffset int64
	previous    bool
	lastEnd     int64
	journal     *rangeJournal
	parts       *rangeJournal
	ahead       int
	stats       transferStats
	slots       chan struct{}
}

func imageClient() *http.Client {
	client := &http.Client{Timeout: 75 * time.Second}
	if base, ok := http.DefaultTransport.(*http.Transport); ok {
		tr := base.Clone()
		tr.TLSHandshakeTimeout = 25 * time.Second
		tr.MaxConnsPerHost = remoteParallelism
		tr.MaxIdleConnsPerHost = remoteParallelism
		client.Transport = tr
	}
	return client
}

func openRemoteFile(ctx context.Context, client *http.Client) (*remoteFile, error) {
	r := &remoteFile{ctx: ctx, client: client, url: macOSRestoreURL, slots: make(chan struct{}, remoteParallelism)}
	r.stats.last = time.Now()
	if _, err := r.fetch(ctx, make([]byte, 1), 0); err != nil {
		return nil, fmt.Errorf("open remote image: %w", err)
	}
	return r, nil
}

//nolint:wsl // Parsing checks are clearer in wire-format order.
func parseContentRange(value string) (int64, int64, int64, error) {
	unitAndRange, total, ok := strings.Cut(value, "/")
	if !ok || total == "" || total == "*" {
		return 0, 0, 0, fmt.Errorf("invalid Content-Range %q", value)
	}
	size, err := strconv.ParseInt(total, 10, 64)
	if err != nil || size <= 0 {
		return 0, 0, 0, fmt.Errorf("invalid Content-Range %q", value)
	}
	rangeValue, ok := strings.CutPrefix(unitAndRange, "bytes ")
	if !ok {
		return 0, 0, 0, fmt.Errorf("invalid Content-Range %q", value)
	}

	startValue, endValue, ok := strings.Cut(rangeValue, "-")
	if !ok {
		return 0, 0, 0, fmt.Errorf("invalid Content-Range %q", value)
	}
	start, startErr := strconv.ParseInt(startValue, 10, 64)
	end, endErr := strconv.ParseInt(endValue, 10, 64)
	if startErr != nil || endErr != nil || start < 0 || end < start || end >= size {
		return 0, 0, 0, fmt.Errorf("invalid Content-Range %q", value)
	}

	return start, end, size, nil
}

//nolint:wsl // Range request validation is clearer in protocol order.
func (r *remoteFile) ReadAt(data []byte, offset int64) (int, error) {
	if len(data) == 0 {
		return 0, nil
	}

	if offset < 0 {
		return 0, errors.New("negative remote image offset")
	}

	if offset >= r.size {
		return 0, io.EOF
	}

	wanted := len(data)
	if remaining := r.size - offset; int64(wanted) > remaining {
		wanted = int(remaining)
	}

	if err := r.ctx.Err(); err != nil {
		return 0, fmt.Errorf("read remote image: %w", err)
	}
	r.mu.Lock()
	if !r.previous || offset != r.lastEnd {
		r.ahead = 0
	}
	if offset >= r.cacheOffset && offset+int64(wanted) <= r.cacheOffset+int64(len(r.cache)) {
		copy(data[:wanted], r.cache[offset-r.cacheOffset:offset-r.cacheOffset+int64(wanted)])
		r.previous, r.lastEnd = true, offset+int64(wanted)
		r.mu.Unlock()
		if wanted != len(data) {
			return wanted, io.EOF
		}

		return wanted, nil
	}
	// Sparse metadata reads stay exact; only a sequential small-read stream
	// earns read-ahead. This avoids fetching large unused image regions.
	fetchSize := wanted
	if r.previous && offset == r.lastEnd && wanted <= remoteReadAheadSize {
		r.ahead = min(remoteMaxAhead, max(remoteReadAheadSize, r.ahead*2))
		fetchSize = int(min(int64(r.ahead), r.size-offset))
	} else {
		r.ahead = 0
	}
	r.previous, r.lastEnd = true, offset+int64(wanted)
	r.mu.Unlock()
	buffer := data[:wanted]
	if fetchSize > wanted {
		buffer = make([]byte, fetchSize)
	}
	count, err := r.readRange(buffer, offset)
	if count == fetchSize && err == nil && fetchSize <= remoteMaxAhead {
		cached := buffer
		if fetchSize == wanted {
			cached = bytes.Clone(buffer)
		}
		r.mu.Lock()
		r.cacheOffset, r.cache = offset, cached
		r.mu.Unlock()
	}
	if fetchSize > wanted {
		copy(data[:wanted], buffer[:min(count, wanted)])
	}
	if count < wanted {
		return count, err
	}
	if wanted != len(data) {
		return wanted, io.EOF
	}

	return wanted, nil
}

// Split only substantial requests. Small sparse reads never trigger speculative
// parallel downloads. Workers write disjoint slices and finish before returning.
func (r *remoteFile) readRange(data []byte, offset int64) (int, error) {
	if len(data) <= remoteMaxChunk {
		return r.readPart(r.ctx, data, offset)
	}
	ctx, cancel := context.WithCancelCause(r.ctx)
	defer cancel(nil)
	var wg sync.WaitGroup
	for worker := range remoteParallelism {
		wg.Go(func() {
			for i := worker * remoteMaxChunk; i < len(data) && ctx.Err() == nil; i += remoteParallelism * remoteMaxChunk {
				part := data[i:min(i+remoteMaxChunk, len(data))]
				if _, err := r.readPart(ctx, part, offset+int64(i)); err != nil {
					cancel(err)
					return
				}
			}
		})
	}
	wg.Wait()
	if err := context.Cause(ctx); err != nil {
		return 0, err
	}
	return len(data), nil
}

func (r *remoteFile) readPart(ctx context.Context, data []byte, offset int64) (int, error) {
	j := r.journal
	if len(data) > remoteSmallReadSize {
		j = r.parts
	}
	if j != nil && j.read(data, offset) {
		return len(data), nil
	}
	// Bound simultaneous requests across concurrent ReadAt callers, even on HTTP/2.
	if r.slots != nil {
		select {
		case r.slots <- struct{}{}:
			defer func() { <-r.slots }()
		case <-ctx.Done():
			return 0, ctx.Err()
		}
	}
	n, err := r.fetch(ctx, data, offset)
	if err == nil && j != nil {
		j.store(data, offset)
	}
	return n, err
}

// Reuse the same retry policy for the one-byte probe and subsequent ranges.
// Retry only the unread suffix after a short body. A mismatched range is fatal.
func (r *remoteFile) fetch(ctx context.Context, data []byte, offset int64) (int, error) {
	var lastErr error
	total := 0
	end := offset + int64(len(data)) - 1
	for attempt := 0; attempt < remoteReadAttempts; attempt++ {
		if err := ctx.Err(); err != nil {
			return total, err
		}
		if attempt > 0 {
			delay := (500 * time.Millisecond) << (attempt - 1)
			r.stats.retry(ctx, attempt, delay)
			select {
			case <-ctx.Done():
				return total, ctx.Err()
			case <-time.After(delay):
			}
		}
		start := offset + int64(total)
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, r.url, nil)
		if err != nil {
			return total, err
		}
		req.Header.Set("User-Agent", restoreImageUserAgent)
		req.Header.Set("Range", fmt.Sprintf("bytes=%d-%d", start, end))
		resp, err := r.client.Do(req)
		if err != nil {
			lastErr = err
			continue
		}
		if resp.StatusCode != http.StatusPartialContent {
			resp.Body.Close()
			lastErr = fmt.Errorf("read remote image range: server returned %s", resp.Status)
			switch resp.StatusCode {
			case 408, 429, 500, 502, 503, 504:
				continue
			default:
				return total, lastErr
			}
		}
		a, b, size, err := parseContentRange(resp.Header.Get("Content-Range"))
		if err != nil || a != start || b != end || (r.size != 0 && size != r.size) || (resp.ContentLength >= 0 && resp.ContentLength != end-start+1) {
			resp.Body.Close()
			return total, fmt.Errorf("unexpected remote image range %q, expected bytes %d-%d (image size %d)", resp.Header.Get("Content-Range"), start, end, r.size)
		}
		// Only the initial probe sets size, before workers start.
		if r.size == 0 {
			r.size = size
		}
		n, readErr := io.ReadFull(io.TeeReader(resp.Body, transferWriter{r.ctx, &r.stats}), data[total:])
		if readErr == nil && resp.ContentLength < 0 {
			extra, extraErr := io.ReadAll(io.LimitReader(resp.Body, 1))
			if extraErr != nil || len(extra) != 0 {
				resp.Body.Close()
				return total, errors.New("invalid remote image response length")
			}
		}
		resp.Body.Close()
		total += n
		if readErr == nil {
			return total, nil
		}
		lastErr = readErr
	}
	return total, fmt.Errorf("read remote image at offset %d: %w", offset+int64(total), lastErr)
}

type transferStats struct {
	mu           sync.Mutex
	last         time.Time
	bytes, prior int64
}

type transferWriter struct {
	ctx   context.Context
	stats *transferStats
}

func (w transferWriter) Write(p []byte) (int, error) {
	s := w.stats
	s.mu.Lock()
	defer s.mu.Unlock()
	s.bytes += int64(len(p))
	if elapsed := time.Since(s.last); elapsed >= time.Second && s.bytes >= 64<<10 {
		rate := float64(s.bytes-s.prior) / elapsed.Seconds()
		reportProgress(w.ctx, fmt.Sprintf("正在下载 Apple 组件 · %.1f MiB · %.2f MiB/s", float64(s.bytes)/(1<<20), rate/(1<<20)))
		s.last, s.prior = time.Now(), s.bytes
	}
	return len(p), nil
}

func (s *transferStats) retry(ctx context.Context, attempt int, delay time.Duration) {
	s.mu.Lock()
	defer s.mu.Unlock()
	reportProgress(ctx, fmt.Sprintf("正在重试 Apple 组件下载（%d/%d，等待 %g 秒）", attempt, remoteReadAttempts-1, delay.Seconds()))
}
