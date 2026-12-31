package main

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"syscall"
)

var stagingJournalPath string // test override

const stagingHMACKeyBytes = 32
const stagingDerivedTokenPrefix = "hmac-v1:"
const stagingMetaKeyPrefix = "_meta:"
const stagingKeyIDMetaField = "_meta:key-id-v1"
const stagingKeyIDValuePrefix = "hmac-key-v1:"

var errMissingStagingKey = errors.New("检测到已有加密设备暂存记录但缺少配套密钥 pending-device-staging.json.key，已保留原记录；请恢复原配套密钥文件后再试")
var errMismatchedStagingKey = errors.New("检测到设备暂存记录 pending-device-staging.json 与配套密钥 .key 不匹配（可能来自不同备份），已保留原记录；请恢复原配套密钥文件后再试")

func resolveStagingJournalPath() string {
	if stagingJournalPath != "" {
		return stagingJournalPath
	}
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return ""
	}
	return filepath.Join(home, "Library", "Application Support", "UnfairPlayDesk", "pending-device-staging.json")
}

func canonicalDeviceJournalKey(udid string) string {
	return strings.ToLower(stripUDIDDashes(udid))
}

// Lock files must keep their inode across journal replacements and process exits.
func stagingLock(suffix string, mode int) (*os.File, error) {
	journal := resolveStagingJournalPath()
	if journal == "" {
		return nil, errors.New("缺少设备暂存记录目录")
	}
	dir := filepath.Dir(journal)
	if err := os.MkdirAll(dir, 0700); err != nil {
		return nil, err
	}
	if info, err := os.Lstat(dir); err != nil || !info.IsDir() {
		return nil, errors.New("设备暂存记录目录无效")
	}
	lock, err := os.OpenFile(journal+suffix, os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0600)
	if err != nil {
		return nil, err
	}
	if info, err := lock.Stat(); err != nil || !info.Mode().IsRegular() {
		lock.Close()
		return nil, errors.New("无效的设备暂存锁文件")
	}
	if err := syscall.Flock(int(lock.Fd()), mode); err != nil {
		lock.Close()
		return nil, err
	}
	return lock, nil
}

func readExistingStagingKey(keyPath string) ([]byte, error) {
	f, err := os.OpenFile(keyPath, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() || info.Size() != stagingHMACKeyBytes {
		return nil, errors.New("设备暂存锁密钥文件无效")
	}
	secret := make([]byte, stagingHMACKeyBytes)
	if _, err := io.ReadFull(f, secret); err != nil {
		return nil, err
	}
	return secret, nil
}

func readStagingJournalEntries(path string) (map[string][]string, bool, error) {
	info, err := os.Lstat(path)
	if err != nil {
		if os.IsNotExist(err) {
			return make(map[string][]string), false, nil
		}
		return nil, false, err
	}
	if !info.Mode().IsRegular() {
		return nil, true, errors.New("设备暂存记录文件无效")
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, true, err
	}
	entries := make(map[string][]string)
	if json.Unmarshal(data, &entries) != nil || entries == nil {
		return nil, true, errors.New("设备暂存记录损坏")
	}
	return entries, true, nil
}

func entriesContainDerivedKeys(entries map[string][]string) bool {
	for key := range entries {
		if strings.HasPrefix(key, stagingDerivedTokenPrefix) {
			return true
		}
	}
	return false
}

func countDeviceJournalEntries(entries map[string][]string) int {
	count := 0
	for key, list := range entries {
		if strings.HasPrefix(key, stagingMetaKeyPrefix) {
			continue
		}
		if len(list) > 0 {
			count++
		}
	}
	return count
}

func stagingKeyIDTag(secret []byte) string {
	mac := hmac.New(sha256.New, secret)
	_, _ = mac.Write([]byte("device-staging-key-id-v1"))
	return fmt.Sprintf("%s%x", stagingKeyIDValuePrefix, mac.Sum(nil))
}

func verifyStagingJournalKeyPair(entries map[string][]string, secret []byte) error {
	if len(entries) == 0 {
		return nil
	}
	recorded, hasMeta := entries[stagingKeyIDMetaField]
	if !hasMeta {
		return nil
	}
	if len(recorded) != 1 || recorded[0] != stagingKeyIDTag(secret) {
		return errMismatchedStagingKey
	}
	return nil
}

// Must only be called while holding stagingLock(".lock", syscall.LOCK_EX).
func loadOrCreateStagingHMACKeyLocked(journalPath string, existingEntries map[string][]string) ([]byte, error) {
	keyPath := journalPath + ".key"
	if secret, err := readExistingStagingKey(keyPath); err == nil {
		if existingEntries == nil {
			parsed, existed, readErr := readStagingJournalEntries(journalPath)
			if readErr != nil {
				return nil, readErr
			}
			if existed {
				existingEntries = parsed
			}
		}
		if err := verifyStagingJournalKeyPair(existingEntries, secret); err != nil {
			return nil, err
		}
		return secret, nil
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}

	// Never mint a new key if an existing journal cannot be inspected or already
	// contains HMAC-derived entries whose companion key was not restored.
	if existingEntries == nil {
		parsed, existed, err := readStagingJournalEntries(journalPath)
		if err != nil {
			return nil, err
		}
		if existed {
			existingEntries = parsed
		}
	}
	if entriesContainDerivedKeys(existingEntries) || existingEntries[stagingKeyIDMetaField] != nil {
		return nil, errMissingStagingKey
	}

	secret := make([]byte, stagingHMACKeyBytes)
	if _, err := rand.Read(secret); err != nil {
		return nil, err
	}
	tmp, err := os.CreateTemp(filepath.Dir(keyPath), ".pending-staging-key-*")
	if err != nil {
		return nil, err
	}
	defer os.Remove(tmp.Name())
	if err := tmp.Chmod(0600); err != nil {
		tmp.Close()
		return nil, err
	}
	_, writeErr := tmp.Write(secret)
	closeErr := tmp.Close()
	if writeErr != nil {
		return nil, writeErr
	}
	if closeErr != nil {
		return nil, closeErr
	}
	if err := os.Rename(tmp.Name(), keyPath); err != nil {
		return nil, err
	}
	return secret, nil
}

func loadOrCreateStagingHMACKey() ([]byte, error) {
	journal := resolveStagingJournalPath()
	if journal == "" {
		return nil, errors.New("缺少设备暂存记录目录")
	}
	lock, err := stagingLock(".lock", syscall.LOCK_EX)
	if err != nil {
		return nil, err
	}
	defer lock.Close()

	return loadOrCreateStagingHMACKeyLocked(journal, nil)
}

func stagingDeviceLockSuffix(canonicalKey string) (string, error) {
	secret, err := loadOrCreateStagingHMACKey()
	if err != nil {
		return "", err
	}
	mac := hmac.New(sha256.New, secret)
	_, _ = mac.Write([]byte("device-staging-v1:"))
	_, _ = mac.Write([]byte(canonicalKey))
	return fmt.Sprintf(".%x.lock", mac.Sum(nil)), nil
}

func stagingDeviceJournalTokenWithSecret(secret []byte, canonicalKey string) string {
	mac := hmac.New(sha256.New, secret)
	_, _ = mac.Write([]byte("device-staging-journal-v1:"))
	_, _ = mac.Write([]byte(canonicalKey))
	return fmt.Sprintf("%s%x", stagingDerivedTokenPrefix, mac.Sum(nil))
}

func stagingDeviceJournalToken(canonicalKey string) (string, error) {
	secret, err := loadOrCreateStagingHMACKey()
	if err != nil {
		return "", err
	}
	return stagingDeviceJournalTokenWithSecret(secret, canonicalKey), nil
}

// Migrate every legacy plaintext UDID key in the journal in one locked pass so
// offline or retired devices do not leave plaintext keys behind on disk.
func migrateAllLegacyJournalEntries(entries map[string][]string, secret []byte) bool {
	if len(entries) == 0 {
		return false
	}
	var legacyKeys []string
	for key := range entries {
		if !strings.HasPrefix(key, stagingDerivedTokenPrefix) && !strings.HasPrefix(key, stagingMetaKeyPrefix) {
			legacyKeys = append(legacyKeys, key)
		}
	}
	if len(legacyKeys) == 0 {
		return false
	}
	for _, rawKey := range legacyKeys {
		legacyList := entries[rawKey]
		delete(entries, rawKey)
		canonical := canonicalDeviceJournalKey(rawKey)
		if canonical == "" {
			continue
		}
		tokenKey := stagingDeviceJournalTokenWithSecret(secret, canonical)
		merged := entries[tokenKey]
		for _, candidate := range legacyList {
			if !validStagingPath(candidate) {
				continue
			}
			exists := false
			for _, item := range merged {
				if item == candidate {
					exists = true
					break
				}
			}
			if !exists {
				merged = append(merged, candidate)
			}
		}
		if len(merged) > 0 {
			entries[tokenKey] = merged
		} else {
			delete(entries, tokenKey)
		}
	}
	return true
}

func claimStaging(udid string) (*os.File, error) {
	key := canonicalDeviceJournalKey(udid)
	if key == "" {
		return nil, errors.New("缺少设备标识")
	}
	suffix, err := stagingDeviceLockSuffix(key)
	if err != nil {
		return nil, err
	}
	return stagingLock(suffix, syscall.LOCK_EX|syscall.LOCK_NB)
}

// The short-lived journal lock serializes edits for different devices. Never
// keep it across device I/O. An unreadable journal must not be overwritten.
func stagingJournalWithKey(edit func(entries map[string][]string, secret []byte) bool) error {
	lock, err := stagingLock(".lock", syscall.LOCK_EX)
	if err != nil {
		return err
	}
	defer lock.Close()
	path := resolveStagingJournalPath()
	entries, existed, err := readStagingJournalEntries(path)
	if err != nil {
		return err
	}
	var existingForKeyCheck map[string][]string
	if existed {
		existingForKeyCheck = entries
	}
	secret, err := loadOrCreateStagingHMACKeyLocked(path, existingForKeyCheck)
	if err != nil {
		return err
	}
	migrated := migrateAllLegacyJournalEntries(entries, secret)
	changed := edit(entries, secret)
	if !migrated && !changed {
		return nil
	}
	if countDeviceJournalEntries(entries) == 0 {
		if !existed {
			return nil
		}
		err := os.Remove(path)
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	entries[stagingKeyIDMetaField] = []string{stagingKeyIDTag(secret)}
	tmp, err := os.CreateTemp(filepath.Dir(path), ".pending-staging-*.json")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	if err := tmp.Chmod(0600); err != nil {
		tmp.Close()
		return err
	}
	err = json.NewEncoder(tmp).Encode(entries)
	if closeErr := tmp.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	return os.Rename(tmp.Name(), path)
}

func validStagingPath(name string) bool {
	return strings.HasPrefix(name, "/PublicStaging/unfairplay-") && strings.HasSuffix(name, ".ipa") &&
		filepath.Dir(name) == "/PublicStaging" && filepath.Clean(name) == name
}

func recordPendingDeviceStaging(udid, remotePath string) error {
	rawKey := canonicalDeviceJournalKey(udid)
	if rawKey == "" || !validStagingPath(remotePath) {
		return errors.New("设备暂存路径无效")
	}
	return stagingJournalWithKey(func(entries map[string][]string, secret []byte) bool {
		tokenKey := stagingDeviceJournalTokenWithSecret(secret, rawKey)
		for _, existing := range entries[tokenKey] {
			if existing == remotePath {
				return false
			}
		}
		entries[tokenKey] = append(entries[tokenKey], remotePath)
		return true
	})
}

func clearPendingDeviceStaging(udid, remotePath string) {
	rawKey := canonicalDeviceJournalKey(udid)
	if rawKey == "" {
		return
	}
	_ = stagingJournalWithKey(func(entries map[string][]string, secret []byte) bool {
		tokenKey := stagingDeviceJournalTokenWithSecret(secret, rawKey)
		list := entries[tokenKey]
		for i, item := range list {
			if item != remotePath {
				continue
			}
			entries[tokenKey] = append(list[:i], list[i+1:]...)
			if len(entries[tokenKey]) == 0 {
				delete(entries, tokenKey)
			}
			return true
		}
		return false
	})
}

func pendingDeviceStagingPaths(udid string) ([]string, error) {
	rawKey := canonicalDeviceJournalKey(udid)
	if rawKey == "" {
		return nil, errors.New("缺少设备标识")
	}
	var pending []string
	err := stagingJournalWithKey(func(entries map[string][]string, secret []byte) bool {
		tokenKey := stagingDeviceJournalTokenWithSecret(secret, rawKey)
		if list := entries[tokenKey]; len(list) > 0 {
			pending = append([]string(nil), list...)
		}
		return false
	})
	return pending, err
}

func isStagingContentionError(err error) bool {
	return errors.Is(err, syscall.EWOULDBLOCK) || errors.Is(err, syscall.EAGAIN)
}

func inspectStagingJournalHealth() error {
	path := resolveStagingJournalPath()
	if path == "" {
		return nil
	}
	if _, err := os.Lstat(path); err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	lock, err := stagingLock(".lock", syscall.LOCK_SH|syscall.LOCK_NB)
	if err != nil {
		if isStagingContentionError(err) {
			return nil
		}
		return err
	}
	defer lock.Close()

	entries, existed, err := readStagingJournalEntries(path)
	if err != nil || !existed || countDeviceJournalEntries(entries) == 0 {
		return err
	}
	if entriesContainDerivedKeys(entries) || entries[stagingKeyIDMetaField] != nil {
		secret, keyErr := readExistingStagingKey(path + ".key")
		if keyErr != nil {
			if errors.Is(keyErr, os.ErrNotExist) {
				return errMissingStagingKey
			}
			return keyErr
		}
		if err := verifyStagingJournalKeyPair(entries, secret); err != nil {
			return err
		}
	}
	return nil
}

func sweepPendingDeviceStaging(afc *AFCClient, udid string) error {
	if _, err := os.Lstat(resolveStagingJournalPath()); err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	lease, err := claimStaging(udid)
	if err != nil {
		if isStagingContentionError(err) {
			return nil
		}
		return err
	} // An active installer owns the entire staging lifetime.
	defer lease.Close()
	return sweepClaimedStaging(afc, udid)
}

func sweepClaimedStaging(afc *AFCClient, udid string) error {
	if afc == nil {
		return nil
	}
	pending, err := pendingDeviceStagingPaths(udid)
	if err != nil {
		return err
	}
	for _, remotePath := range pending {
		if !validStagingPath(remotePath) {
			continue
		}
		if err := afc.RemovePath(remotePath); err == nil || isAFCNotFound(err) {
			clearPendingDeviceStaging(udid, remotePath)
		}
	}
	return nil
}
