package main

import (
	"archive/zip"
	"crypto/rand"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"time"

	"howett.net/plist"
)

type IPAPackageSummary struct {
	BundleID   string   `json:"bundle_id"`
	AppName    string   `json:"app_name"`
	Version    string   `json:"version"`
	Selectors  []string `json:"selectors,omitempty"`
	IsC1F2     bool     `json:"is_c1f2"`
	SizeBytes  int64    `json:"size_bytes"`
}

type InstallOutcome struct {
	Success          bool                `json:"success"`
	UDID             string              `json:"udid"`
	DeviceName       string              `json:"device_name"`
	BundleID         string              `json:"bundle_id"`
	AppName          string              `json:"app_name"`
	Version          string              `json:"version"`
	AlreadyInstalled bool                `json:"already_installed"`
	Sync             *AirFairSyncOutcome `json:"sync,omitempty"`
	ElapsedMS        int64               `json:"elapsed_ms"`
}

func parseSINFSelectorQuick(blob []byte) (string, bool) {
	if len(blob) < 16 || string(blob[4:8]) != "sinf" {
		return "", false
	}
	rootSize := int(binary.BigEndian.Uint32(blob[0:4]))
	if rootSize < 16 || rootSize > len(blob) {
		return "", false
	}
	var schiStart, schiEnd int
	for c := 8; c+8 <= rootSize; {
		sz := int(binary.BigEndian.Uint32(blob[c : c+4]))
		if sz < 8 || c+sz > rootSize {
			return "", false
		}
		if string(blob[c+4:c+8]) == "schi" {
			schiStart, schiEnd = c+8, c+sz
			break
		}
		c += sz
	}
	if schiEnd <= schiStart {
		return "", false
	}
	var user, key uint32
	var hasUser, hasKey bool
	for c := schiStart; c+8 <= schiEnd; {
		sz := int(binary.BigEndian.Uint32(blob[c : c+4]))
		if sz < 8 || c+sz > schiEnd {
			return "", false
		}
		typ := string(blob[c+4 : c+8])
		if typ == "user" && sz == 12 {
			user = binary.BigEndian.Uint32(blob[c+8 : c+12])
			hasUser = true
		} else if typ == "key " && sz == 12 {
			key = binary.BigEndian.Uint32(blob[c+8 : c+12])
			hasKey = true
		}
		c += sz
	}
	if !hasUser || !hasKey {
		return "", false
	}
	return fmt.Sprintf("%08x:%08x", user, key), true
}

type pinnedLocalIPA struct {
	file *os.File
	stat syscall.Stat_t
}

func (p *pinnedLocalIPA) Close() error {
	if p == nil || p.file == nil {
		return nil
	}
	err := p.file.Close()
	p.file = nil
	return err
}

func (p *pinnedLocalIPA) verifyUnchanged() error {
	if p == nil || p.file == nil {
		return errors.New("本地 IPA 文件句柄不可用。")
	}
	var current syscall.Stat_t
	if err := syscall.Fstat(int(p.file.Fd()), &current); err != nil {
		return fmt.Errorf("无法复核本地 IPA 文件状态：%w", err)
	}
	if (current.Mode&syscall.S_IFMT) != syscall.S_IFREG ||
		current.Dev != p.stat.Dev ||
		current.Ino != p.stat.Ino ||
		current.Size != p.stat.Size ||
		current.Mtimespec != p.stat.Mtimespec {
		return errors.New("所选 IPA 文件在检查或传输期间已被修改，已停止安装。")
	}
	return nil
}

func openPinnedLocalIPA(ipaPath string) (*pinnedLocalIPA, error) {
	if !strings.EqualFold(filepath.Ext(ipaPath), ".ipa") {
		return nil, errors.New("只能安装 .ipa 格式的应用包。")
	}
	linfo, err := os.Lstat(ipaPath)
	if err != nil {
		return nil, fmt.Errorf("无法读取 IPA 文件：%w", err)
	}
	if linfo.Mode()&os.ModeSymlink != 0 || !linfo.Mode().IsRegular() || linfo.Size() <= 0 {
		return nil, errors.New("所选 IPA 不是有效的普通文件（不支持符号链接或空文件）。")
	}
	lstatSys, ok := linfo.Sys().(*syscall.Stat_t)
	if !ok {
		return nil, errors.New("无法读取本地 IPA 文件系统标识。")
	}
	fd, err := syscall.Open(ipaPath, syscall.O_RDONLY|syscall.O_NOFOLLOW, 0)
	if err != nil {
		return nil, fmt.Errorf("无法打开 IPA 文件：%w", err)
	}
	f := os.NewFile(uintptr(fd), ipaPath)
	if f == nil {
		_ = syscall.Close(fd)
		return nil, errors.New("无法创建本地 IPA 文件句柄。")
	}
	var fstat syscall.Stat_t
	if err := syscall.Fstat(fd, &fstat); err != nil {
		_ = f.Close()
		return nil, fmt.Errorf("无法校验 IPA 文件状态：%w", err)
	}
	if (fstat.Mode&syscall.S_IFMT) != syscall.S_IFREG || fstat.Size <= 0 ||
		fstat.Dev != lstatSys.Dev || fstat.Ino != lstatSys.Ino ||
		fstat.Size != lstatSys.Size || fstat.Mtimespec != lstatSys.Mtimespec {
		_ = f.Close()
		return nil, errors.New("打开期间 IPA 文件发生变化，请重新选择。")
	}
	return &pinnedLocalIPA{file: f, stat: fstat}, nil
}

func inspectOpenedIPA(pinned *pinnedLocalIPA) (IPAPackageSummary, error) {
	var summary IPAPackageSummary
	if err := pinned.verifyUnchanged(); err != nil {
		return summary, err
	}
	summary.SizeBytes = pinned.stat.Size

	zr, err := zip.NewReader(pinned.file, pinned.stat.Size)
	if err != nil {
		return summary, fmt.Errorf("无法打开 IPA 压缩包：%w", err)
	}

	selectorSet := make(map[string]bool)
	for _, f := range zr.File {
		clean := path.Clean(f.Name)
		parts := strings.Split(clean, "/")
		if len(parts) == 3 && parts[0] == "Payload" && strings.HasSuffix(parts[1], ".app") && parts[2] == "Info.plist" {
			rc, openErr := f.Open()
			if openErr != nil {
				return summary, openErr
			}
			raw, readErr := io.ReadAll(io.LimitReader(rc, 4*1024*1024))
			rc.Close()
			if readErr != nil {
				return summary, readErr
			}
			var infoMap map[string]any
			if _, unmarshalErr := plist.Unmarshal(raw, &infoMap); unmarshalErr == nil {
				summary.BundleID, _ = infoMap["CFBundleIdentifier"].(string)
				if disp, ok := infoMap["CFBundleDisplayName"].(string); ok && strings.TrimSpace(disp) != "" {
					summary.AppName = strings.TrimSpace(disp)
				} else if name, ok := infoMap["CFBundleName"].(string); ok && strings.TrimSpace(name) != "" {
					summary.AppName = strings.TrimSpace(name)
				}
				if ver, ok := infoMap["CFBundleShortVersionString"].(string); ok && strings.TrimSpace(ver) != "" {
					summary.Version = strings.TrimSpace(ver)
				} else if bver, ok := infoMap["CFBundleVersion"].(string); ok {
					summary.Version = strings.TrimSpace(bver)
				}
			}
		}
		if strings.Contains(clean, "/SC_Info/") && strings.HasSuffix(strings.ToLower(clean), ".sinf") && f.UncompressedSize64 <= 1024*1024 {
			rc, openErr := f.Open()
			if openErr == nil {
				raw, readErr := io.ReadAll(io.LimitReader(rc, 1024*1024))
				rc.Close()
				if readErr == nil {
					if sel, ok := parseSINFSelectorQuick(raw); ok && !selectorSet[sel] {
						selectorSet[sel] = true
						summary.Selectors = append(summary.Selectors, sel)
					}
				}
			}
		}
	}
	if summary.BundleID == "" {
		return summary, errors.New("IPA 缺少有效的 Payload/*.app/Info.plist (CFBundleIdentifier)。")
	}
	if summary.AppName == "" {
		summary.AppName = summary.BundleID
	}
	if len(summary.Selectors) > 0 {
		allC1F2 := true
		for _, sel := range summary.Selectors {
			if sel != "e3cfae50:00000002" {
				allC1F2 = false
				break
			}
		}
		summary.IsC1F2 = allC1F2
	}
	if err := pinned.verifyUnchanged(); err != nil {
		return summary, err
	}
	return summary, nil
}

func inspectLocalIPA(ipaPath string) (IPAPackageSummary, error) {
	pinned, err := openPinnedLocalIPA(ipaPath)
	if err != nil {
		return IPAPackageSummary{}, err
	}
	defer pinned.Close()
	return inspectOpenedIPA(pinned)
}

func isBundleInstalled(lockdown *LockdownClient, bundleID string) (bool, error) {
	conn, err := lockdown.StartService("com.apple.mobile.installation_proxy")
	if err != nil {
		return false, err
	}
	defer conn.Close()

	req := map[string]any{
		"Command": "Lookup",
		"ClientOptions": map[string]any{
			"BundleIDs":        []string{bundleID},
			"ReturnAttributes": []string{"CFBundleIdentifier"},
		},
	}
	if err := sendBigEndianXMLPlist(conn, req, 15*time.Second); err != nil {
		return false, err
	}
	reply, err := recvBigEndianPlist(conn, 15*time.Second)
	if err != nil {
		return false, err
	}
	lookup, _ := reply["LookupResult"].(map[string]any)
	if lookup == nil {
		return false, nil
	}
	_, exists := lookup[bundleID]
	return exists, nil
}

func translateInstallError(code, desc string, pkg IPAPackageSummary) error {
	combined := strings.ToLower(code + " " + desc)
	if strings.Contains(combined, "fairplay keybag") || strings.Contains(combined, "matching key") {
		if !pkg.IsC1F2 && len(pkg.Selectors) > 0 {
			return fmt.Errorf("设备 FairPlay Keybag 缺少此 IPA 的授权密钥 (%s)。此 IPA 尚未转换为 c1f2 永久签名格式，请先使用对应账户模型执行「转换为 c1f2 永久签名」并同步设备授权。\n原始信息：%s (%s)",
				strings.Join(pkg.Selectors, ", "), desc, code)
		}
		return fmt.Errorf("设备 FairPlay Keybag 尚未写入 c1f2 授权密钥。请先执行「3u AirFair 授权同步」（或勾选安装前同步），再安装此 IPA。\n原始信息：%s (%s)",
			desc, code)
	}
	if strings.Contains(combined, "applicationverificationfailed") || strings.Contains(combined, "failed to verify code signature") {
		if len(pkg.Selectors) == 0 {
			return fmt.Errorf("设备拒绝安装：代码签名校验未通过。已解密（移除加密标记与 SINF）的分析版 IPA 需要开发者证书重新签名才能安装；若要免签永久安装，请使用未解密的原始加密 IPA 进行 c1f2 转换。\n原始信息：%s (%s)",
				desc, code)
		}
		return fmt.Errorf("设备应用签名验证失败：%s (%s)", desc, code)
	}
	if desc != "" {
		return fmt.Errorf("设备安装失败 (%s)：%s", code, desc)
	}
	return fmt.Errorf("设备安装失败：%s", code)
}

var (
	stagingJournalMu   sync.Mutex
	stagingJournalPath string
)

func resolveStagingJournalPath() string {
	stagingJournalMu.Lock()
	override := stagingJournalPath
	stagingJournalMu.Unlock()
	if override != "" {
		return override
	}
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return ""
	}
	return filepath.Join(home, "Library", "Application Support", "UnfairPlayDesk", "pending-device-staging.json")
}

func loadStagingJournalLocked(journalFile string) map[string][]string {
	entries := map[string][]string{}
	if journalFile == "" {
		return entries
	}
	info, err := os.Lstat(journalFile)
	if err != nil || !info.Mode().IsRegular() {
		return entries
	}
	raw, err := os.ReadFile(journalFile)
	if err != nil || len(raw) == 0 {
		return entries
	}
	_ = json.Unmarshal(raw, &entries)
	if entries == nil {
		entries = map[string][]string{}
	}
	return entries
}

func saveStagingJournalLocked(journalFile string, entries map[string][]string) {
	if journalFile == "" {
		return
	}
	dir := filepath.Dir(journalFile)
	if dInfo, err := os.Lstat(dir); err == nil && dInfo.Mode()&os.ModeSymlink != 0 {
		return
	}
	if len(entries) == 0 {
		_ = os.Remove(journalFile)
		return
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return
	}
	payload, err := json.Marshal(entries)
	if err != nil {
		return
	}
	tmp, err := os.CreateTemp(dir, ".pending-staging-*.json")
	if err != nil {
		return
	}
	tmpPath := tmp.Name()
	_ = tmp.Chmod(0o600)
	if _, err := tmp.Write(payload); err != nil {
		tmp.Close()
		_ = os.Remove(tmpPath)
		return
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpPath)
		return
	}
	_ = os.Rename(tmpPath, journalFile)
}

func canonicalDeviceJournalKey(udid string) string {
	return strings.ToLower(stripUDIDDashes(udid))
}

func recordPendingDeviceStaging(udid, remotePath string) {
	key := canonicalDeviceJournalKey(udid)
	if key == "" || !strings.HasPrefix(remotePath, "/PublicStaging/unfairplay-") {
		return
	}
	stagingJournalMu.Lock()
	defer stagingJournalMu.Unlock()
	jPath := stagingJournalPath
	if jPath == "" {
		jPath = resolveStagingJournalPathLocked()
	}
	entries := loadStagingJournalLocked(jPath)
	for _, existing := range entries[key] {
		if existing == remotePath {
			return
		}
	}
	entries[key] = append(entries[key], remotePath)
	saveStagingJournalLocked(jPath, entries)
}

func clearPendingDeviceStaging(udid, remotePath string) {
	key := canonicalDeviceJournalKey(udid)
	if key == "" || remotePath == "" {
		return
	}
	stagingJournalMu.Lock()
	defer stagingJournalMu.Unlock()
	jPath := stagingJournalPath
	if jPath == "" {
		jPath = resolveStagingJournalPathLocked()
	}
	entries := loadStagingJournalLocked(jPath)
	list := entries[key]
	if len(list) == 0 {
		return
	}
	var kept []string
	for _, item := range list {
		if item != remotePath {
			kept = append(kept, item)
		}
	}
	if len(kept) == 0 {
		delete(entries, key)
	} else {
		entries[key] = kept
	}
	saveStagingJournalLocked(jPath, entries)
}

func resolveStagingJournalPathLocked() string {
	home, err := os.UserHomeDir()
	if err != nil || home == "" {
		return ""
	}
	return filepath.Join(home, "Library", "Application Support", "UnfairPlayDesk", "pending-device-staging.json")
}

func sweepPendingDeviceStaging(afc *AFCClient, udid string) {
	if afc == nil {
		return
	}
	key := canonicalDeviceJournalKey(udid)
	if key == "" {
		return
	}
	stagingJournalMu.Lock()
	jPath := stagingJournalPath
	if jPath == "" {
		jPath = resolveStagingJournalPathLocked()
	}
	entries := loadStagingJournalLocked(jPath)
	pending := append([]string(nil), entries[key]...)
	stagingJournalMu.Unlock()

	for _, remotePath := range pending {
		if !strings.HasPrefix(remotePath, "/PublicStaging/unfairplay-") {
			clearPendingDeviceStaging(udid, remotePath)
			continue
		}
		if err := afc.RemovePath(remotePath); err == nil {
			clearPendingDeviceStaging(udid, remotePath)
		}
	}
}

func cleanupDeviceStagingFile(dev MuxDevice, lockdown *LockdownClient, udid, stagingPath string) bool {
	if stagingPath == "" {
		return true
	}
	tryAFC := func(ld *LockdownClient) bool {
		if ld == nil {
			return false
		}
		afc, err := startAFC(ld)
		if err != nil {
			return false
		}
		defer afc.Close()
		if err := afc.RemovePath(stagingPath); err == nil {
			clearPendingDeviceStaging(udid, stagingPath)
			return true
		}
		return false
	}
	if tryAFC(lockdown) {
		return true
	}
	freshLD, err := dialLockdown(dev, true)
	if err != nil {
		return false
	}
	defer freshLD.Close()
	return tryAFC(freshLD)
}

func watchCancelConn(cancelCh <-chan struct{}, conn net.Conn) func() {
	if cancelCh == nil || conn == nil {
		return func() {}
	}
	done := make(chan struct{})
	go func() {
		select {
		case <-cancelCh:
			_ = conn.SetDeadline(time.Now())
			_ = conn.Close()
		case <-done:
		}
	}()
	return func() { close(done) }
}

func installIPAToDevice(lockdown *LockdownClient, ipaPath string, withSync, skipIfInstalled bool, serverOverride string, cancelCh <-chan struct{}, emit progressFunc) (InstallOutcome, error) {
	var outcome InstallOutcome
	started := time.Now()
	pinned, err := openPinnedLocalIPA(ipaPath)
	if err != nil {
		return outcome, err
	}
	defer pinned.Close()

	pkg, err := inspectOpenedIPA(pinned)
	if err != nil {
		return outcome, err
	}
	udid := normalizeUDID(lockdown.dev.SerialNumber)
	devName := lockdown.GetString("", "DeviceName")
	if devName == "" {
		devName = "iOS 设备"
	}

	var syncOutcome *AirFairSyncOutcome
	if withSync {
		select {
		case <-cancelCh:
			return outcome, errOperationCancelled
		default:
		}
		synced, syncErr := runAirFairSync(lockdown, serverOverride, emit)
		if syncErr != nil {
			return outcome, syncErr
		}
		syncOutcome = &synced
	}

	if skipIfInstalled {
		emit("stage", "正在检查设备已安装应用状态", 0, 0)
		installed, checkErr := isBundleInstalled(lockdown, pkg.BundleID)
		if checkErr == nil && installed {
			return InstallOutcome{
				Success:          true,
				UDID:             udid,
				DeviceName:       devName,
				BundleID:         pkg.BundleID,
				AppName:          pkg.AppName,
				Version:          pkg.Version,
				AlreadyInstalled: true,
				Sync:             syncOutcome,
				ElapsedMS:        time.Since(started).Milliseconds(),
			}, nil
		}
	}

	if err := pinned.verifyUnchanged(); err != nil {
		return outcome, err
	}

	emit("stage", fmt.Sprintf("正在准备传输 %s 到 %s", pkg.AppName, devName), 0, 0)
	afc, err := startAFC(lockdown)
	if err != nil {
		return outcome, err
	}
	sweepPendingDeviceStaging(afc, udid)
	if err := afc.MakeDir("/PublicStaging"); err != nil {
		afc.Close()
		return outcome, err
	}
	var token [6]byte
	_, _ = rand.Read(token[:])
	stagingPath := "/PublicStaging/unfairplay-" + hex.EncodeToString(token[:]) + ".ipa"
	recordPendingDeviceStaging(udid, stagingPath)

	installSucceeded := false
	cleanupAttempted := false
	ensureStagingCleaned := func() bool {
		if installSucceeded || cleanupAttempted {
			return true
		}
		cleanupAttempted = true
		return cleanupDeviceStagingFile(lockdown.dev, lockdown, udid, stagingPath)
	}
	defer func() {
		if !installSucceeded {
			_ = ensureStagingCleaned()
		}
	}()

	stopAFCWatch := watchCancelConn(cancelCh, afc.conn)
	lastPct := -1
	err = afc.UploadPinnedFile(pinned, stagingPath, cancelCh, func(sent, total int64) {
		if total <= 0 {
			return
		}
		pct := int((sent * 100) / total)
		if pct > 100 {
			pct = 100
		}
		if pct != lastPct {
			lastPct = pct
			emit("upload", fmt.Sprintf("正在传输 IPA 到设备 (%.1f / %.1f MiB)", float64(sent)/(1<<20), float64(total)/(1<<20)), pct, 100)
		}
	})
	stopAFCWatch()
	if err != nil {
		if rmErr := afc.RemovePath(stagingPath); rmErr == nil {
			clearPendingDeviceStaging(udid, stagingPath)
			cleanupAttempted = true
		}
		afc.Close()
		cleaned := ensureStagingCleaned()
		if !cleaned {
			return outcome, fmt.Errorf("传输 IPA 到设备未完成：%w（设备暂存文件将在下次连接此设备时自动清理）", err)
		}
		return outcome, fmt.Errorf("传输 IPA 到设备失败：%w", err)
	}
	afc.Close()

	select {
	case <-cancelCh:
		if !ensureStagingCleaned() {
			return outcome, fmt.Errorf("%w（设备暂存文件将在下次连接此设备时自动清理）", errOperationCancelled)
		}
		return outcome, errOperationCancelled
	default:
	}

	emit("install", "正在请求设备安装应用", 0, 100)
	proxyConn, err := lockdown.StartService("com.apple.mobile.installation_proxy")
	if err != nil {
		return outcome, err
	}
	defer proxyConn.Close()
	stopProxyWatch := watchCancelConn(cancelCh, proxyConn)
	defer stopProxyWatch()

	installReq := map[string]any{
		"Command":       "Install",
		"PackagePath":   stagingPath,
		"ClientOptions": map[string]any{},
	}
	if err := sendBigEndianXMLPlist(proxyConn, installReq, 20*time.Second); err != nil {
		return outcome, fmt.Errorf("发送安装指令失败：%w", err)
	}

	for {
		reply, recvErr := recvBigEndianPlist(proxyConn, 120*time.Second)
		if recvErr != nil {
			select {
			case <-cancelCh:
				proxyConn.Close()
				if !ensureStagingCleaned() {
					return outcome, fmt.Errorf("%w（设备暂存文件将在下次连接此设备时自动清理）", errOperationCancelled)
				}
				return outcome, errOperationCancelled
			default:
			}
			return outcome, fmt.Errorf("等待设备安装进度失败：%w", recvErr)
		}
		if errCode, _ := reply["Error"].(string); errCode != "" {
			errDesc, _ := reply["ErrorDescription"].(string)
			return outcome, translateInstallError(errCode, errDesc, pkg)
		}
		status, _ := reply["Status"].(string)
		if status == "Complete" {
			installSucceeded = true
			clearPendingDeviceStaging(udid, stagingPath)
			emit("install", "设备已完成安装", 100, 100)
			break
		}
		pct, ok := toUint32(reply["PercentComplete"])
		if !ok {
			pct = 0
		}
		msg := "正在安装到设备"
		if status != "" {
			msg = "正在安装到设备 · " + status
		}
		emit("install", msg, int(pct), 100)
	}

	return InstallOutcome{
		Success:          true,
		UDID:             udid,
		DeviceName:       devName,
		BundleID:         pkg.BundleID,
		AppName:          pkg.AppName,
		Version:          pkg.Version,
		AlreadyInstalled: false,
		Sync:             syncOutcome,
		ElapsedMS:        time.Since(started).Milliseconds(),
	}, nil
}
