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

// Repeat the session details in each non-sensitive event so a coalesced
// terminal read or log truncation doesn't invalidate the QR code.
type session struct {
	Link    string `json:"link"`
	Expires int64  `json:"expires"`
	Stage   int    `json:"stage"`
	mu      sync.Mutex
}

const (
	waiting = iota + 1
	openedPage
	requestedFile
	sentFile
)

func (s *session) advance(stage int) error {
	if s == nil {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if stage <= s.Stage {
		return nil
	}
	s.Stage = stage
	return json.NewEncoder(os.Stdout).Encode(s)
}
