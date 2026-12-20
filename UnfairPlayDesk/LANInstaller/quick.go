package main

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/url"
	"os"
	"strings"
	"sync"
)

const manifestProvider = "https://api.palera.in/genPlist"

// The public service receives only the installer URL, never the QR capability.
// A different LAN client cannot use the installer's URL.
func (s *share) packagePath(client string) string {
	mac := hmac.New(sha256.New, s.assetKey)
	mac.Write([]byte(client))
	return "/ipa/" + hex.EncodeToString(mac.Sum(nil)) + "/install.ipa"
}

func (s *share) publicManifest(client string) string {
	q := url.Values{}
	q.Set("name", s.app.Title)
	q.Set("bundleid", s.app.ID)
	q.Set("version", s.app.Version)
	q.Set("fetchurl", "http://"+s.host+s.packagePath(client))
	return manifestProvider + "?" + strings.ReplaceAll(q.Encode(), "+", "%20")
}

// Every event is a complete snapshot for the local desktop, including after
// terminal buffers are trimmed. Only the local process sees client addresses.
type session struct {
	Link     string         `json:"link,omitempty"`
	Expires  int64          `json:"expires"`
	Stage    int            `json:"stage"`
	Clients  map[string]int `json:"clients,omitempty"`
	Overflow bool           `json:"overflow,omitempty"`
	Failure  string         `json:"failure,omitempty"`
	mu       sync.Mutex
}

const (
	waiting = iota + 1
	openedPage
	requestedFile
	sentFile
)
const maxClients = 32

func (s *session) advance(client string, stage int) error {
	if s == nil {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.Failure != "" {
		return nil
	}
	if client == "" {
		if s.Stage != 0 {
			return nil
		}
		s.Stage = waiting
	} else {
		if s.Clients == nil {
			s.Clients = make(map[string]int)
		}
		previous := s.Clients[client]
		if stage <= previous {
			return nil
		}
		if previous == 0 && len(s.Clients) >= maxClients {
			if s.Overflow {
				return nil
			}
			s.Overflow = true
		} else {
			s.Clients[client] = stage
		}
		// The overall stage may go backwards when a new phone joins.
		s.Stage = sentFile
		for _, progress := range s.Clients {
			s.Stage = min(s.Stage, progress)
		}
		if s.Overflow {
			s.Stage = waiting
		}
	}
	return json.NewEncoder(os.Stdout).Encode(s)
}

func (s *session) invalidate() {
	if s == nil {
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.Failure != "" {
		return
	}
	s.Failure = "IPA 已变化或无法读取，安装链接已失效。请关闭窗口并重新选择文件。"
	s.Link, s.Stage, s.Clients, s.Overflow = "", 0, nil, false
	_ = json.NewEncoder(os.Stdout).Encode(s)
}
