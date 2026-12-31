package main

import (
	"context"
	"crypto/sha256"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestDeviceRequestRejectsRedirect(t *testing.T) {
	for _, status := range []int{301, 302, 303, 307, 308} {
		calls := 0
		client := deviceHTTPClient(handlerRoundTripper{handler: func(w http.ResponseWriter, r *http.Request) {
			calls++
			w.Header().Set("Location", "https://unapproved.invalid/")
			w.WriteHeader(status)
		}})
		_, err := postAirFairPack(context.Background(), client, "https://fixture.invalid/", []byte("fixture"), 0)
		if err == nil || calls != 1 {
			t.Fatalf("status %d: requests %d, error %v", status, calls, err)
		}
	}
}

func TestDeviceRequestCancellation(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	started := make(chan struct{})
	done := make(chan error, 1)
	client := deviceHTTPClient(handlerRoundTripper{handler: func(w http.ResponseWriter, r *http.Request) {
		close(started)
		select {
		case <-r.Context().Done():
			w.WriteHeader(499)
		case <-time.After(3 * time.Second):
			t.Error("request was not cancelled")
		}
	}})
	go func() {
		_, err := postAirFairPack(ctx, client, "https://fixture.invalid/", nil, 0)
		done <- err
	}()
	select {
	case <-started:
		cancel()
	case <-time.After(time.Second):
		t.Fatal("no test request")
	}
	select {
	case err := <-done:
		if err == nil {
			t.Fatal("cancelled request succeeded")
		}
	case <-time.After(time.Second):
		t.Fatal("request did not stop")
	}
	for _, cmd := range []string{"list", "sync", "install"} {
		if err := runCLI(ctx, []string{cmd}); !errors.Is(err, context.Canceled) {
			t.Fatalf("cancelled %s did not stop before I/O: %v", cmd, err)
		}
	}
}

func TestStagingLeaseAndJournal(t *testing.T) {
	old := stagingJournalPath
	stagingJournalPath = filepath.Join(t.TempDir(), "journal.json")
	defer func() { stagingJournalPath = old }()
	first, err := claimStaging("aA-BB")
	if err != nil {
		t.Fatal(err)
	}
	if concurrent, err := claimStaging("aabb"); err == nil {
		concurrent.Close()
		t.Fatal("same device was not excluded")
	}
	other, err := claimStaging("ccdd")
	if err != nil {
		t.Fatal(err)
	}
	other.Close()
	first.Close()
	recovered, err := claimStaging("aabb")
	if err != nil {
		t.Fatal(err)
	}
	defer recovered.Close()

	// Verify lock filename uses a local 0600 HMAC key rather than raw UDID or unsalted SHA-256.
	unsaltedHex := fmt.Sprintf("%x", sha256.Sum256([]byte("aabb")))
	entries, err := os.ReadDir(filepath.Dir(stagingJournalPath))
	if err != nil {
		t.Fatal(err)
	}
	var sawDeviceLock bool
	for _, entry := range entries {
		name := entry.Name()
		if strings.Contains(name, "aabb") || strings.Contains(name, unsaltedHex) {
			t.Fatalf("staging file leaked raw or unsalted UDID digest: %s", name)
		}
		if strings.HasSuffix(name, ".lock") && name != "journal.json.lock" {
			sawDeviceLock = true
		}
	}
	if !sawDeviceLock {
		t.Fatal("expected keyed per-device lock file")
	}
	keyInfo, err := os.Lstat(stagingJournalPath + ".key")
	if err != nil || !keyInfo.Mode().IsRegular() || keyInfo.Mode().Perm() != 0600 || keyInfo.Size() != stagingHMACKeyBytes {
		t.Fatalf("unexpected staging HMAC key metadata: info=%+v err=%v", keyInfo, err)
	}

	// Another directory generates an independent key and distinct lock suffix.
	suffixOne, err := stagingDeviceLockSuffix("aabb")
	if err != nil {
		t.Fatal(err)
	}
	stagingJournalPath = filepath.Join(t.TempDir(), "journal.json")
	suffixTwo, err := stagingDeviceLockSuffix("aabb")
	if err != nil {
		t.Fatal(err)
	}
	if suffixOne == suffixTwo {
		t.Fatalf("expected distinct keyed lock suffixes across independent directories, got %s", suffixOne)
	}

	// Corrupted key file must not be silently overwritten.
	if err := os.WriteFile(stagingJournalPath+".key", []byte("short"), 0600); err != nil {
		t.Fatal(err)
	}
	if badLease, err := claimStaging("aabb"); err == nil {
		badLease.Close()
		t.Fatal("corrupted staging key was silently accepted or overwritten")
	}

	// Journal contents must use HMAC-derived keys (mode 0600) and migrate legacy raw UDID keys.
	stagingJournalPath = filepath.Join(t.TempDir(), "journal.json")
	const sampleUDID = "00008150-0011223344556677"
	const canonicalSample = "000081500011223344556677"
	unsaltedSample := fmt.Sprintf("%x", sha256.Sum256([]byte(canonicalSample)))
	if err := recordPendingDeviceStaging(sampleUDID, "/PublicStaging/unfairplay-first.ipa"); err != nil {
		t.Fatal(err)
	}
	journalInfo, err := os.Lstat(stagingJournalPath)
	if err != nil || !journalInfo.Mode().IsRegular() || journalInfo.Mode().Perm() != 0600 {
		t.Fatalf("unexpected journal permissions/stat: info=%+v err=%v", journalInfo, err)
	}
	rawBytes, err := os.ReadFile(stagingJournalPath)
	if err != nil {
		t.Fatal(err)
	}
	rawText := string(rawBytes)
	if strings.Contains(strings.ToLower(rawText), "00008150") ||
		strings.Contains(strings.ToLower(rawText), "0011223344556677") ||
		strings.Contains(strings.ToLower(rawText), unsaltedSample) ||
		!strings.Contains(rawText, `"hmac-v1:`) {
		t.Fatalf("journal leaked readable or unsalted UDID: %s", rawText)
	}
	lockSuffix, err := stagingDeviceLockSuffix(canonicalSample)
	if err != nil {
		t.Fatal(err)
	}
	lockHex := strings.TrimSuffix(strings.TrimPrefix(lockSuffix, "."), ".lock")
	if strings.Contains(rawText, lockHex) {
		t.Fatalf("journal token must be domain-separated from lock filename digest: %s", rawText)
	}

	// Seed a multi-device legacy raw-UDID journal (Device A online, Device B offline) and verify
	// reading ONLY Device A migrates ALL legacy keys in one atomic pass while keeping Device B readable.
	const secondUDID = "00008150-8899AABBCCDDEEFF"
	const canonicalSecond = "000081508899aabbccddeeff"
	legacyJSON := `{` +
		`"` + canonicalSample + `":["/PublicStaging/unfairplay-legacy.ipa","/PublicStaging/unfairplay-second.ipa"],` +
		`"` + canonicalSecond + `":["/PublicStaging/unfairplay-offline-b.ipa"]` +
		`}`
	if err := os.WriteFile(stagingJournalPath, []byte(legacyJSON), 0600); err != nil {
		t.Fatal(err)
	}
	migratedPaths, err := pendingDeviceStagingPaths(sampleUDID)
	if err != nil || len(migratedPaths) != 2 || migratedPaths[0] != "/PublicStaging/unfairplay-legacy.ipa" {
		t.Fatalf("legacy journal read failed: paths=%v err=%v", migratedPaths, err)
	}
	afterMigrateBytes, err := os.ReadFile(stagingJournalPath)
	if err != nil {
		t.Fatal(err)
	}
	afterMigrateLower := strings.ToLower(string(afterMigrateBytes))
	if strings.Contains(afterMigrateLower, canonicalSample) ||
		strings.Contains(afterMigrateLower, canonicalSecond) ||
		strings.Contains(afterMigrateLower, "8899aabbccddeeff") ||
		!strings.Contains(string(afterMigrateBytes), `"hmac-v1:`) {
		t.Fatalf("multi-device legacy raw UDID keys were not migrated in one pass: %s", string(afterMigrateBytes))
	}
	clearPendingDeviceStaging(sampleUDID, "/PublicStaging/unfairplay-legacy.ipa")
	clearPendingDeviceStaging(sampleUDID, "/PublicStaging/unfairplay-second.ipa")

	// After Device A finishes cleanup, Device B's migrated entry remains on disk without any plaintext UDID.
	remainingBytes, err := os.ReadFile(stagingJournalPath)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(strings.ToLower(string(remainingBytes)), canonicalSecond) {
		t.Fatalf("offline device B leaked plaintext UDID after device A cleanup: %s", string(remainingBytes))
	}

	// Simulate partial backup restore: journal with hmac-v1 entry exists, but .key file is missing.
	keyPath := stagingJournalPath + ".key"
	backupKeyPath := stagingJournalPath + ".key.bak"
	if err := os.Rename(keyPath, backupKeyPath); err != nil {
		t.Fatal(err)
	}
	if paths, err := pendingDeviceStagingPaths(secondUDID); !errors.Is(err, errMissingStagingKey) {
		t.Fatalf("expected errMissingStagingKey when .key is absent for existing hmac journal, got paths=%v err=%v", paths, err)
	}
	if err := recordPendingDeviceStaging(secondUDID, "/PublicStaging/unfairplay-extra.ipa"); !errors.Is(err, errMissingStagingKey) {
		t.Fatalf("expected errMissingStagingKey on record without companion .key, got err=%v", err)
	}
	if lease, err := claimStaging(secondUDID); !errors.Is(err, errMissingStagingKey) {
		if lease != nil {
			lease.Close()
		}
		t.Fatalf("expected errMissingStagingKey on claimStaging without companion .key, got err=%v", err)
	}
	if _, err := os.Lstat(keyPath); !os.IsNotExist(err) {
		t.Fatalf("missing companion .key must not be replaced by a new random key: err=%v", err)
	}
	afterMissingKeyBytes, err := os.ReadFile(stagingJournalPath)
	if err != nil || string(afterMissingKeyBytes) != string(remainingBytes) {
		t.Fatalf("journal was modified while companion .key was missing")
	}

	// Restore companion .key and verify Device B's pending path is recovered and cleaned cleanly.
	if err := os.Rename(backupKeyPath, keyPath); err != nil {
		t.Fatal(err)
	}
	deviceBPaths, err := pendingDeviceStagingPaths(secondUDID)
	if err != nil || len(deviceBPaths) != 1 || deviceBPaths[0] != "/PublicStaging/unfairplay-offline-b.ipa" {
		t.Fatalf("failed to recover device B paths after restoring .key: paths=%v err=%v", deviceBPaths, err)
	}
	clearPendingDeviceStaging(secondUDID, "/PublicStaging/unfairplay-offline-b.ipa")
	if _, err := os.Lstat(stagingJournalPath); !os.IsNotExist(err) {
		t.Fatalf("expected empty staging journal to be removed, got err=%v", err)
	}

	stagingJournalPath = filepath.Join(t.TempDir(), "journal.json")
	if err := os.WriteFile(stagingJournalPath, []byte("{"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := recordPendingDeviceStaging("aabb", "/PublicStaging/unfairplay-example.ipa"); err == nil {
		t.Fatal("damaged journal was silently replaced")
	}
}

func TestStagingMixedBackupAndHealthCheck(t *testing.T) {
	old := stagingJournalPath
	defer func() { stagingJournalPath = old }()

	const device = "00008150-0000000000000001"
	const stagedPath = "/PublicStaging/unfairplay-fixture1.ipa"

	journalA := filepath.Join(t.TempDir(), "journal.json")
	journalB := filepath.Join(t.TempDir(), "journal.json")

	// Healthy baseline: no journal yet -> health check is nil.
	stagingJournalPath = journalA
	if err := inspectStagingJournalHealth(); err != nil {
		t.Fatalf("expected healthy empty state, got %v", err)
	}
	if err := recordPendingDeviceStaging(device, stagedPath); err != nil {
		t.Fatal(err)
	}
	if err := inspectStagingJournalHealth(); err != nil {
		t.Fatalf("expected healthy paired journal+key state, got %v", err)
	}
	origBytes, err := os.ReadFile(journalA)
	if err != nil {
		t.Fatal(err)
	}

	// Move A's companion .key aside -> missing key error detected by both read and scan health check.
	if err := os.Rename(journalA+".key", journalA+".bak"); err != nil {
		t.Fatal(err)
	}
	if _, err := pendingDeviceStagingPaths(device); !errors.Is(err, errMissingStagingKey) {
		t.Fatalf("expected errMissingStagingKey, got %v", err)
	}
	if err := inspectStagingJournalHealth(); !errors.Is(err, errMissingStagingKey) {
		t.Fatalf("expected inspectStagingJournalHealth to report errMissingStagingKey, got %v", err)
	}

	// Create independent backup B and mix B's .key with A's journal -> must fail closed with errMismatchedStagingKey!
	stagingJournalPath = journalB
	if err := recordPendingDeviceStaging(device, stagedPath); err != nil {
		t.Fatal(err)
	}
	stagingJournalPath = journalA
	if err := os.Rename(journalB+".key", journalA+".key"); err != nil {
		t.Fatal(err)
	}
	if paths, err := pendingDeviceStagingPaths(device); !errors.Is(err, errMismatchedStagingKey) || len(paths) != 0 {
		t.Fatalf("expected errMismatchedStagingKey on mixed backup restore, got paths=%v err=%v", paths, err)
	}
	if err := inspectStagingJournalHealth(); !errors.Is(err, errMismatchedStagingKey) {
		t.Fatalf("expected inspectStagingJournalHealth to report errMismatchedStagingKey, got %v", err)
	}
	if lease, err := claimStaging(device); !errors.Is(err, errMismatchedStagingKey) {
		if lease != nil {
			lease.Close()
		}
		t.Fatalf("expected claimStaging to reject mismatched key, got %v", err)
	}
	afterMixedBytes, err := os.ReadFile(journalA)
	if err != nil || string(afterMixedBytes) != string(origBytes) {
		t.Fatal("journalA was mutated during mixed-backup rejection")
	}

	// Restore A's matching companion .key -> paths recover cleanly and health check clears.
	if err := os.Rename(journalA+".bak", journalA+".key"); err != nil {
		t.Fatal(err)
	}
	paths, err := pendingDeviceStagingPaths(device)
	if err != nil || len(paths) != 1 || paths[0] != stagedPath {
		t.Fatalf("expected 1 recovered path after restoring matching key, got paths=%v err=%v", paths, err)
	}
	if err := inspectStagingJournalHealth(); err != nil {
		t.Fatalf("expected nil health check after restoring matching key, got %v", err)
	}

	// Backward compatibility: an older Build 81 journal without _meta:key-id-v1 still reads and clears cleanly.
	var legacyTokenMap map[string][]string
	token, err := stagingDeviceJournalToken(canonicalDeviceJournalKey(device))
	if err != nil {
		t.Fatal(err)
	}
	legacyTokenMap = map[string][]string{token: {stagedPath}}
	legacyNoMeta := fmt.Sprintf("{%q:[%q]}", token, stagedPath)
	_ = legacyTokenMap
	if err := os.WriteFile(journalA, []byte(legacyNoMeta), 0600); err != nil {
		t.Fatal(err)
	}
	compatPaths, err := pendingDeviceStagingPaths(device)
	if err != nil || len(compatPaths) != 1 || compatPaths[0] != stagedPath {
		t.Fatalf("Build 81 journal without _meta failed compat read: paths=%v err=%v", compatPaths, err)
	}
	clearPendingDeviceStaging(device, stagedPath)
	if _, err := os.Lstat(journalA); !os.IsNotExist(err) {
		t.Fatalf("expected journal to be removed after clearing last entry, got %v", err)
	}
}
