package main

import (
	"errors"
	"os"
	"sync"
	"syscall"
	"time"
)

// Monitor the original descriptor for writes. A metadata-only change on macOS
// changes ctime too, so the fallback deliberately fails closed without a watch.
type fileWatch struct {
	queue   int
	mu      sync.Mutex
	changed bool
}

func monitor(f *os.File) *fileWatch {
	k, err := syscall.Kqueue()
	if err != nil {
		return nil
	}
	syscall.CloseOnExec(k)
	event := syscall.Kevent_t{Ident: uint64(f.Fd()), Filter: syscall.EVFILT_VNODE, Flags: syscall.EV_ADD | syscall.EV_ONESHOT,
		Fflags: syscall.NOTE_WRITE | syscall.NOTE_EXTEND | syscall.NOTE_DELETE | syscall.NOTE_REVOKE | syscall.NOTE_RENAME}
	if _, err = syscall.Kevent(k, []syscall.Kevent_t{event}, nil, nil); err != nil {
		syscall.Close(k)
		return nil
	}
	return &fileWatch{queue: k}
}

func (w *fileWatch) clean() bool {
	w.mu.Lock()
	defer w.mu.Unlock()
	if !w.changed {
		var event [1]syscall.Kevent_t
		n, err := syscall.Kevent(w.queue, nil, event[:], &syscall.Timespec{})
		w.changed = err != nil || n != 0
	}
	return !w.changed
}

func (s *share) revoke() {
	s.events.invalidate()
	s.invalid.Store(true)
}

func (s *share) validFile() bool {
	if s.invalid.Load() {
		return false
	}
	if !s.unchanged() {
		s.revoke()
		return false
	}
	return !s.invalid.Load()
}

func (s *share) unchanged() bool {
	current, err := os.Lstat(s.file.Name())
	opened, e := s.file.Stat()
	if err != nil || e != nil || stamp(current) != stamp(s.info) || stamp(opened) != stamp(s.info) {
		return false
	}
	if s.watch == nil {
		return fullStamp(current) == fullStamp(s.info) && fullStamp(opened) == fullStamp(s.info)
	}
	return s.watch.clean()
}

func (s *share) expired() bool {
	return s.events != nil && s.events.Expires > 0 && time.Now().Unix() >= s.events.Expires
}

// Guard long transfers too, without sharing the seek offset of concurrent requests.
func (s *share) ReadAt(p []byte, offset int64) (int, error) {
	if s.watch != nil && !s.watch.clean() {
		s.revoke()
	}
	if s.expired() || s.invalid.Load() || (s.watch == nil && !s.validFile()) {
		return 0, errors.New("安装文件已变化或链接已到期")
	}
	return s.file.ReadAt(p, offset)
}
