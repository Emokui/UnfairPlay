package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"
)

type progressEvent struct {
	Phase     string `json:"phase"`
	Message   string `json:"message"`
	Completed int    `json:"completed,omitempty"`
	Total     int    `json:"total,omitempty"`
	ElapsedMS int64  `json:"elapsed_ms"`
}

type progressFunc func(phase, message string, completed, total int)

type DeviceListEntry struct {
	UDID            string   `json:"udid"`
	Name            string   `json:"name"`
	ProductType     string   `json:"product_type"`
	ProductVersion  string   `json:"product_version"`
	BuildVersion    string   `json:"build_version,omitempty"`
	Connection      string   `json:"connection"`
	Paired          bool     `json:"paired"`
	AirFairSynced   bool     `json:"airfair_synced"`
	AirFairStatus   string   `json:"airfair_status"`
	SyncedSelectors []string `json:"synced_selectors,omitempty"`
	SyncedProviders []string `json:"synced_providers,omitempty"`
	StatusHint      string   `json:"status_hint,omitempty"`
	StagingWarning  string   `json:"staging_warning,omitempty"`
}

var cliStarted = time.Now()

func emitStderrProgress(phase, message string, completed, total int) {
	ev := progressEvent{
		Phase:     phase,
		Message:   message,
		Completed: completed,
		Total:     total,
		ElapsedMS: time.Since(cliStarted).Milliseconds(),
	}
	_ = json.NewEncoder(os.Stderr).Encode(ev)
}

func printStdoutJSON(value any) error {
	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	return enc.Encode(value)
}

func inspectConnectedDevice(ctx context.Context, dev MuxDevice) DeviceListEntry {
	connLabel := "USB"
	if dev.HasUSB && dev.HasNetwork {
		connLabel = "USB + Wi-Fi"
	} else if !dev.HasUSB && dev.HasNetwork {
		connLabel = "Wi-Fi"
	}
	entry := DeviceListEntry{
		UDID:          normalizeUDID(dev.SerialNumber),
		Connection:    connLabel,
		AirFairStatus: string(AirFairStateUnknown),
	}

	lockdown, err := dialLockdown(dev, true)
	if err == nil {
		defer lockdown.Close()
		defer watchCancelConn(ctx.Done(), lockdown.conn)()
		entry.Paired = true
		entry.Name = lockdown.GetString("", "DeviceName")
		entry.ProductType = lockdown.GetString("", "ProductType")
		entry.ProductVersion = lockdown.GetString("", "ProductVersion")
		entry.BuildVersion = lockdown.GetString("", "BuildVersion")
		if afc, afcErr := startAFC(lockdown); afcErr == nil {
			defer watchCancelConn(ctx.Done(), afc.conn)()
			if ctx.Err() == nil {
				if sweepErr := sweepPendingDeviceStaging(afc, entry.UDID); sweepErr != nil {
					entry.StagingWarning = sweepErr.Error()
				}
			}
			state, selectors, providers := inspectDeviceAirFairState(afc, entry.UDID)
			entry.AirFairStatus = string(state)
			entry.AirFairSynced = state == AirFairStateSynced
			entry.SyncedSelectors = selectors
			entry.SyncedProviders = providers
			afc.Close()
		}
	} else {
		entry.Paired = false
		entry.StatusHint = err.Error()
		if rawLD, rawErr := dialLockdown(dev, false); rawErr == nil {
			entry.Name = rawLD.GetString("", "DeviceName")
			entry.ProductType = rawLD.GetString("", "ProductType")
			entry.ProductVersion = rawLD.GetString("", "ProductVersion")
			entry.BuildVersion = rawLD.GetString("", "BuildVersion")
			rawLD.Close()
		}
	}
	if strings.TrimSpace(entry.Name) == "" {
		if entry.ProductType != "" {
			entry.Name = entry.ProductType
		} else {
			entry.Name = "iOS 设备"
		}
	}
	return entry
}

func runListCommand(ctx context.Context, args []string) error {
	fs := flag.NewFlagSet("list", flag.ContinueOnError)
	if err := fs.Parse(args); err != nil {
		return err
	}
	muxDevices, err := listMuxDevices()
	if err != nil {
		return err
	}
	entries := make([]DeviceListEntry, 0, len(muxDevices))
	var stagingWarning string
	if healthErr := inspectStagingJournalHealth(); healthErr != nil {
		stagingWarning = healthErr.Error()
	}
	for _, dev := range muxDevices {
		if err := ctx.Err(); err != nil {
			return err
		}
		item := inspectConnectedDevice(ctx, dev)
		if stagingWarning == "" && item.StagingWarning != "" {
			stagingWarning = item.StagingWarning
		}
		entries = append(entries, item)
	}
	resp := map[string]any{
		"success": true,
		"devices": entries,
	}
	if stagingWarning != "" {
		resp["staging_warning"] = stagingWarning
	}
	return printStdoutJSON(resp)
}

func runSyncCommand(ctx context.Context, args []string) error {
	fs := flag.NewFlagSet("sync", flag.ContinueOnError)
	udid := fs.String("udid", "", "Target device UDID")
	provider := fs.String("provider", AirFairProviderI4, "AirFair service provider: i4 (a775) or 3u (c1f2)")
	server := fs.String("server", "", "Override AirFair server URL")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *udid == "" && fs.NArg() > 0 {
		*udid = fs.Arg(0)
	}
	if _, err := resolveAirFairProvider(*provider); err != nil {
		return err
	}
	emitStderrProgress("stage", "正在查找并连接 iOS 设备", 0, 0)
	dev, err := resolveMuxDevice(*udid)
	if err != nil {
		return err
	}
	lockdown, err := dialLockdown(dev, true)
	if err != nil {
		return err
	}
	defer lockdown.Close()

	outcome, err := runAirFairSync(ctx, lockdown, *provider, *server, emitStderrProgress)
	if err != nil {
		return err
	}
	return printStdoutJSON(map[string]any{
		"success":      true,
		"udid":         outcome.UDID,
		"device_name":  outcome.DeviceName,
		"provider":     outcome.Provider,
		"selector":     outcome.Selector,
		"endpoint":     outcome.Endpoint,
		"rq_bytes":     outcome.RQBytes,
		"rs_bytes":     outcome.RSBytes,
		"rs_sig_bytes": outcome.RSSigBytes,
		"auth_numbers": outcome.AuthNumbers,
		"elapsed_ms":   outcome.ElapsedMS,
	})
}

func runInstallCommand(ctx context.Context, args []string) error {
	fs := flag.NewFlagSet("install", flag.ContinueOnError)
	udid := fs.String("udid", "", "Target device UDID")
	ipaPath := fs.String("ipa", "", "Local IPA file path")
	withSync := fs.Bool("sync", false, "Run AirFair keybag sync before installing")
	skipIfInstalled := fs.Bool("skip-if-installed", false, "Skip install if bundle identifier is already installed")
	provider := fs.String("provider", "", "AirFair service provider: i4 (a775) or 3u (c1f2)")
	server := fs.String("server", "", "Override AirFair server URL")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if strings.TrimSpace(*ipaPath) == "" {
		return errors.New("请通过 --ipa 指定要安装的 IPA 文件路径。")
	}
	if strings.TrimSpace(*provider) != "" {
		if _, err := resolveAirFairProvider(*provider); err != nil {
			return err
		}
	}
	emitStderrProgress("stage", "正在核对 IPA 与连接 iOS 设备", 0, 0)
	dev, err := resolveMuxDevice(*udid)
	if err != nil {
		return err
	}
	lockdown, err := dialLockdown(dev, true)
	if err != nil {
		return err
	}
	defer lockdown.Close()

	outcome, err := installIPAToDevice(ctx, lockdown, *ipaPath, *withSync, *skipIfInstalled, *provider, *server, emitStderrProgress)
	if err != nil {
		return err
	}
	return printStdoutJSON(outcome)
}

func printUsage() {
	fmt.Fprintln(os.Stdout, "Usage: ios-sync <list|sync|install> [flags]")
}

func runCLI(ctx context.Context, args []string) error {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" || args[0] == "help" {
		printUsage()
		return nil
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	switch args[0] {
	case "list":
		return runListCommand(ctx, args[1:])
	case "sync":
		return runSyncCommand(ctx, args[1:])
	case "install":
		return runInstallCommand(ctx, args[1:])
	default:
		return fmt.Errorf("未知子命令：%s", args[0])
	}
}

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	err := runCLI(ctx, os.Args[1:])
	cancelled := ctx.Err() != nil
	stop()
	if cancelled {
		os.Exit(130)
	}
	if err != nil {
		if errors.Is(err, errOperationCancelled) {
			os.Exit(130)
		}
		fmt.Fprintln(os.Stderr, "error:", err)
		_ = json.NewEncoder(os.Stdout).Encode(map[string]any{
			"success": false,
			"error":   err.Error(),
		})
		os.Exit(1)
	}
}
