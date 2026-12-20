package main

import (
	"fmt"
	"net/http"
	"sync"
)

type span struct{ first, end int64 }
type delivery struct {
	mu       sync.Mutex
	received map[string][]span
}

// Ranges are half-open. Merge overlaps and retries per client only. Never
// claim completion on partial writes, errors, HEAD, or multipart responses.
func (d *delivery) complete(client string, t *transfer, size int64) bool {
	if t.failed || !t.send || t.count <= 0 {
		return false
	}
	if t.status == http.StatusOK {
		return t.count == size
	}
	if t.status != http.StatusPartialContent {
		return false
	}
	var first, last, total int64
	if _, err := fmt.Sscanf(t.Header().Get("Content-Range"), "bytes %d-%d/%d", &first, &last, &total); err != nil ||
		total != size || first < 0 || last < first || last >= size || t.count != last-first+1 {
		return false
	}
	add := span{first, last + 1}
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.received == nil {
		d.received = map[string][]span{}
	}
	previous := d.received[client]
	if len(previous) == 0 && len(d.received) >= maxClients {
		return false
	}
	merged := make([]span, 0, len(previous)+1)
	for _, r := range previous {
		switch {
		case r.end < add.first:
			merged = append(merged, r)
		case add.end < r.first:
			merged = append(merged, add)
			add = r
		default:
			add = span{min(r.first, add.first), max(r.end, add.end)}
		}
	}
	merged = append(merged, add)
	if len(merged) > 512 {
		delete(d.received, client)
		return false
	}
	d.received[client] = merged
	return len(merged) == 1 && merged[0] == (span{0, size})
}
