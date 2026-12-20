package main

import (
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"strings"
	"sync"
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
	UDID           string `json:"udid"`
	Name           string `json:"name"`
	ProductType    string `json:"product_type"`
	ProductVersion string `json:"product_version"`
	BuildVersion   string `json:"build_version,omitempty"`
	Connection     string `json:"connection"`
	Paired         bool   `json:"paired"`
	AirFairSynced  bool   `json:"airfair_synced"`
	AirFairStatus  string `json:"airfair_status"`
	StatusHint     string `json:"status_hint,omitempty"`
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

func inspectConnectedDevice(dev MuxDevice) DeviceListEntry {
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
		entry.Paired = true
		entry.Name = lockdown.GetString("", "DeviceName")
		entry.ProductType = lockdown.GetString("", "ProductType")
		entry.ProductVersion = lockdown.GetString("", "ProductVersion")
		entry.BuildVersion = lockdown.GetString("", "BuildVersion")
		if afc, afcErr := startAFC(lockdown); afcErr == nil {
			sweepPendingDeviceStaging(afc, entry.UDID)
			state := checkDeviceAirFairState(afc, entry.UDID)
			entry.AirFairStatus = string(state)
			entry.AirFairSynced = state == AirFairStateSynced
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

func runListCommand(args []string) error {
	fs := flag.NewFlagSet("list", flag.ContinueOnError)
	if err := fs.Parse(args); err != nil {
		return err
	}
	muxDevices, err := listMuxDevices()
	if err != nil {
		return err
	}
	entries := make([]DeviceListEntry, 0, len(muxDevices))
	for _, dev := range muxDevices {
		entries = append(entries, inspectConnectedDevice(dev))
	}
	return printStdoutJSON(map[string]any{
		"success": true,
		"devices": entries,
	})
}

func runSyncCommand(args []string) error {
	fs := flag.NewFlagSet("sync", flag.ContinueOnError)
	udid := fs.String("udid", "", "Target device UDID")
	server := fs.String("server", "", "Override 3u AirFair server URL")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if *udid == "" && fs.NArg() > 0 {
		*udid = fs.Arg(0)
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

	outcome, err := runAirFairSync(lockdown, *server, emitStderrProgress)
	if err != nil {
		return err
	}
	return printStdoutJSON(map[string]any{
		"success":      true,
		"udid":         outcome.UDID,
		"device_name":  outcome.DeviceName,
		"endpoint":     outcome.Endpoint,
		"rq_bytes":     outcome.RQBytes,
		"rs_bytes":     outcome.RSBytes,
		"rs_sig_bytes": outcome.RSSigBytes,
		"auth_numbers": outcome.AuthNumbers,
		"elapsed_ms":   outcome.ElapsedMS,
	})
}

func runInstallCommand(args []string, cancelCh <-chan struct{}) error {
	fs := flag.NewFlagSet("install", flag.ContinueOnError)
	udid := fs.String("udid", "", "Target device UDID")
	ipaPath := fs.String("ipa", "", "Local IPA file path")
	withSync := fs.Bool("sync", false, "Run 3u AirFair keybag sync before installing")
	skipIfInstalled := fs.Bool("skip-if-installed", false, "Skip install if bundle identifier is already installed")
	server := fs.String("server", "", "Override 3u AirFair server URL")
	if err := fs.Parse(args); err != nil {
		return err
	}
	if strings.TrimSpace(*ipaPath) == "" {
		return errors.New("请通过 --ipa 指定要安装的 IPA 文件路径。")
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

	outcome, err := installIPAToDevice(lockdown, *ipaPath, *withSync, *skipIfInstalled, *server, cancelCh, emitStderrProgress)
	if err != nil {
		return err
	}
	return printStdoutJSON(outcome)
}

func printUsage() {
	fmt.Fprintln(os.Stdout, "Usage: ios-sync <list|sync|install> [flags]")
}

func runCLI(args []string, cancelCh <-chan struct{}) error {
	if len(args) == 0 || args[0] == "-h" || args[0] == "--help" || args[0] == "help" {
		printUsage()
		return nil
	}
	switch args[0] {
	case "list":
		return runListCommand(args[1:])
	case "sync":
		return runSyncCommand(args[1:])
	case "install":
		return runInstallCommand(args[1:], cancelCh)
	default:
		return fmt.Errorf("未知子命令：%s", args[0])
	}
}

func main() {
	cancelCh := make(chan struct{})
	var closeOnce sync.Once
	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGTERM, syscall.SIGINT)
	go func() {
		if _, ok := <-sigCh; ok {
			closeOnce.Do(func() { close(cancelCh) })
		}
	}()
	err := runCLI(os.Args[1:], cancelCh)
	signal.Stop(sigCh)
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
