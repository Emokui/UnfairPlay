package main

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/cookiejar"
	"strings"
	"time"

	"howett.net/plist"
)

const (
	airFairMagic      uint32 = 0x35467891
	airFairMarkerDir1        = "/iTunes_Control"
	airFairMarkerDir2        = "/iTunes_Control/iTunes"
	airFairMarkerPath        = "/iTunes_Control/iTunes/unfairplay-airfair.plist"
	threeUAccPath            = "/iTunes_Control/iTunes/3utools.acc"

	packKindStep2Req  uint16 = 0x64D2
	packKindStep2Resp uint16 = 0x64CB
	packKindStep3Req  uint16 = 0x64CC
	packKindStep3Resp uint16 = 0x64CD
	packKindStep3Msg  uint16 = 0x64CF
	packKindStep3Code uint16 = 0x64C9

	airFairUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"

	AirFairProviderI4 = "i4"
	AirFairProvider3U = "3u"

	AirFairSelectorC1F2 = "e3cfae50:00000002"
	AirFairSelectorA775 = "a775eea7:00000005"
)

type AirFairProviderSpec struct {
	ID          string
	DisplayName string
	Profile     string
	Selector    string
	Endpoints   []string
}

var i4AirFairEndpoints = []string{
	"https://a2-s.i4.cn?pc_vs=9.01.010",
	"https://a1-s.i4.cn?pc_vs=9.01.010",
}

var threeUAirFairEndpoints = []string{
	"https://a2-s.3u.com?pc_vs=9.01.010",
	"https://a1-s.3u.com?pc_vs=9.01.010",
}

func resolveAirFairProvider(raw string) (AirFairProviderSpec, error) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "", "i4", "a775":
		return AirFairProviderSpec{
			ID:          AirFairProviderI4,
			DisplayName: "i4 AirFair",
			Profile:     "a775",
			Selector:    AirFairSelectorA775,
			Endpoints:   i4AirFairEndpoints,
		}, nil
	case "3u", "threeu", "c1f2":
		return AirFairProviderSpec{
			ID:          AirFairProvider3U,
			DisplayName: "3u AirFair",
			Profile:     "c1f2",
			Selector:    AirFairSelectorC1F2,
			Endpoints:   threeUAirFairEndpoints,
		}, nil
	default:
		return AirFairProviderSpec{}, fmt.Errorf("未知 AirFair 授权服务 %q（支持 i4 或 3u）", raw)
	}
}

func providerForSelector(selector string) string {
	switch strings.ToLower(strings.TrimSpace(selector)) {
	case AirFairSelectorA775:
		return AirFairProviderI4
	case AirFairSelectorC1F2:
		return AirFairProvider3U
	default:
		return ""
	}
}

var airFairHTTPTransport http.RoundTripper

type AirFairSyncOutcome struct {
	UDID        string `json:"udid"`
	DeviceName  string `json:"device_name"`
	Provider    string `json:"provider"`
	Selector    string `json:"selector"`
	Endpoint    string `json:"endpoint"`
	RQBytes     int    `json:"rq_bytes"`
	RSBytes     int    `json:"rs_bytes"`
	RSSigBytes  int    `json:"rs_sig_bytes"`
	AuthNumbers string `json:"auth_numbers"`
	ElapsedMS   int64  `json:"elapsed_ms"`
}

// crc16XMODEM implements CRC-16/XMODEM (poly 0x1021, init 0x0000), matching
// Python's binascii.crc_hqx(data, 0) & 0xFFFF.
func crc16XMODEM(data []byte) uint16 {
	var crc uint16
	for _, b := range data {
		crc ^= uint16(b) << 8
		for i := 0; i < 8; i++ {
			if crc&0x8000 != 0 {
				crc = (crc << 1) ^ 0x1021
			} else {
				crc <<= 1
			}
		}
	}
	return crc
}

func makeAirFairPack(region []byte, kind uint16) []byte {
	out := make([]byte, 12+len(region))
	binary.LittleEndian.PutUint32(out[0:4], airFairMagic)
	binary.LittleEndian.PutUint16(out[4:6], kind)
	binary.LittleEndian.PutUint16(out[6:8], crc16XMODEM(region))
	binary.LittleEndian.PutUint32(out[8:12], uint32(len(region)))
	copy(out[12:], region)
	return out
}

func parseAirFairPack(data []byte) (uint16, uint16, []byte, error) {
	if len(data) < 6 {
		return 0, 0, nil, fmt.Errorf("AirFair 响应包过短 (%d 字节)", len(data))
	}
	magic := binary.LittleEndian.Uint32(data[0:4])
	if magic != airFairMagic {
		return 0, 0, nil, fmt.Errorf("AirFair 响应魔数异常 (%#x)", magic)
	}
	if len(data) < 12 {
		if data[4] == 0xC9 {
			return packKindStep3Code, 0, data[4:], fmt.Errorf("AirFair 服务返回错误码 %#x", data[5])
		}
		return 0, 0, nil, fmt.Errorf("AirFair 响应包过短 (%d 字节)", len(data))
	}
	kind := binary.LittleEndian.Uint16(data[4:6])
	crc := binary.LittleEndian.Uint16(data[6:8])
	length := binary.LittleEndian.Uint32(data[8:12])
	if uint64(len(data)) < 12+uint64(length) {
		if data[4] == 0xC9 {
			return packKindStep3Code, 0, data[4:], fmt.Errorf("AirFair 服务返回错误码 %#x", data[5])
		}
		return 0, 0, nil, fmt.Errorf("AirFair 响应包截断 (期望 %d 字节，实际 %d 字节)", length, len(data)-12)
	}
	region := data[12 : 12+int(length)]
	if kind == packKindStep3Code {
		code := data[5]
		if len(region) > 1 {
			code = region[1]
		} else if len(region) == 1 {
			code = region[0]
		}
		return packKindStep3Code, crc, region, fmt.Errorf("AirFair 服务返回错误码 %#x", code)
	}
	if data[4] == 0xC9 {
		return packKindStep3Code, crc, region, fmt.Errorf("AirFair 服务返回错误码 %#x", data[5])
	}
	return kind, crc, region, nil
}

// The consent dialog names exact recipients. Never forward device data to a redirect.
func deviceHTTPClient(transport http.RoundTripper) *http.Client {
	jar, _ := cookiejar.New(nil)
	return &http.Client{
		Jar: jar, Transport: transport, Timeout: 20 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
}

func postAirFairPack(ctx context.Context, client *http.Client, endpoint string, region []byte, kind uint16) ([]byte, error) {
	body := makeAirFairPack(region, kind)
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", airFairUserAgent)
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("Accept", "*/*")
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	respBytes, err := io.ReadAll(io.LimitReader(resp.Body, 16*1024*1024))
	if err != nil {
		return nil, err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, fmt.Errorf("AirFair 服务 (%s) 返回 HTTP %d", endpoint, resp.StatusCode)
	}
	return respBytes, nil
}

func airFairStep2(ctx context.Context, udid string, provider AirFairProviderSpec, serverOverride string) (*http.Client, string, uint32, []byte, error) {
	udidHex := stripUDIDDashes(udid)
	if len(udidHex) == 0 || len(udidHex)%2 != 0 {
		return nil, "", 0, nil, fmt.Errorf("设备 UDID 格式无效 (%s)", udid)
	}
	if _, err := hex.DecodeString(udidHex); err != nil {
		return nil, "", 0, nil, fmt.Errorf("设备 UDID 非十六进制编码 (%s)", udid)
	}
	region := make([]byte, 4+len(udidHex))
	binary.LittleEndian.PutUint32(region[0:4], uint32(len(udidHex)))
	copy(region[4:], udidHex)

	endpoints := provider.Endpoints
	if len(endpoints) == 0 {
		endpoints = i4AirFairEndpoints
	}
	if strings.TrimSpace(serverOverride) != "" {
		endpoints = []string{strings.TrimSpace(serverOverride)}
	}

	var lastErr error
	for _, endpoint := range endpoints {
		if err := ctx.Err(); err != nil {
			return nil, "", 0, nil, err
		}
		client := deviceHTTPClient(airFairHTTPTransport)
		data, err := postAirFairPack(ctx, client, endpoint, region, packKindStep2Req)
		if err != nil {
			lastErr = fmt.Errorf("请求 %s Step 2 失败：%w", endpoint, err)
			continue
		}
		kind, _, payload, err := parseAirFairPack(data)
		if err != nil {
			lastErr = err
			continue
		}
		if kind != packKindStep2Resp {
			lastErr = fmt.Errorf("Step 2 响应类型异常 (%#x)", kind)
			continue
		}
		if len(payload) < 8 {
			lastErr = errors.New("Step 2 响应负载过短")
			continue
		}
		val := binary.LittleEndian.Uint32(payload[0:4])
		grappaLen := binary.LittleEndian.Uint32(payload[4:8])
		if uint64(len(payload)) < 8+uint64(grappaLen) || grappaLen == 0 {
			lastErr = fmt.Errorf("Step 2 Grappa 数据长度异常 (%d)", grappaLen)
			continue
		}
		grappa := append([]byte(nil), payload[8:8+int(grappaLen)]...)
		return client, endpoint, val, grappa, nil
	}
	return nil, "", 0, nil, lastErr
}

func buildStep3Region(fp FairPlayDeviceInfo, step2Val uint32, udidHex string, readyGrappa, rq, rqSig []byte) ([]byte, error) {
	udidBytes, err := hex.DecodeString(udidHex)
	if err != nil {
		return nil, fmt.Errorf("解码设备 UDID 失败：%w", err)
	}
	var buf bytes.Buffer
	writeU32 := func(v uint32) {
		var b [4]byte
		binary.LittleEndian.PutUint32(b[:], v)
		buf.Write(b[:])
	}
	writeBlob := func(b []byte) {
		writeU32(uint32(len(b)))
		buf.Write(b)
	}
	writeU32(fp.DeviceType)
	writeU32(fp.KeyTypeSupport)
	writeU32(step2Val)
	writeBlob(udidBytes)
	writeBlob(fp.Certificate)
	writeBlob(readyGrappa)
	writeBlob(rq)
	writeBlob(rqSig)
	return buf.Bytes(), nil
}

func airFairStep3(ctx context.Context, client *http.Client, endpoint string, region []byte) ([]byte, []byte, string, error) {
	data, err := postAirFairPack(ctx, client, endpoint, region, packKindStep3Req)
	if err != nil {
		return nil, nil, "", fmt.Errorf("请求 Step 3 失败：%w", err)
	}
	kind, _, payload, err := parseAirFairPack(data)
	if err != nil {
		return nil, nil, "", err
	}
	switch kind {
	case packKindStep3Resp:
		pos := 0
		readChunk := func(name string) ([]byte, error) {
			if pos+4 > len(payload) {
				return nil, fmt.Errorf("Step 3 %s 长度字段截断", name)
			}
			rawLen := binary.LittleEndian.Uint32(payload[pos : pos+4])
			pos += 4
			if uint64(rawLen) > uint64(len(payload)-pos) {
				return nil, fmt.Errorf("Step 3 %s 数据截断", name)
			}
			n := int(rawLen)
			chunk := append([]byte(nil), payload[pos:pos+n]...)
			pos += n
			return chunk, nil
		}
		rs, err := readChunk("afsync.rs")
		if err != nil {
			return nil, nil, "", err
		}
		rsSig, err := readChunk("afsync.rs.sig")
		if err != nil {
			return nil, nil, "", err
		}
		numbers, err := readChunk("auth_numbers")
		if err != nil {
			return nil, nil, "", err
		}
		return rs, rsSig, string(bytes.TrimRight(numbers, "\x00")), nil
	case packKindStep3Msg:
		msg := string(payload)
		if len(payload) >= 4 {
			rawLen := binary.LittleEndian.Uint32(payload[0:4])
			if uint64(rawLen) <= uint64(len(payload)-4) {
				msg = string(payload[4 : 4+int(rawLen)])
			}
		}
		return nil, nil, "", fmt.Errorf("AirFair 服务拒绝授权请求：%s", strings.TrimSpace(msg))
	default:
		return nil, nil, "", fmt.Errorf("AirFair Step 3 返回未知响应类型 (%#x)", kind)
	}
}

func sendATCPlist(conn net.Conn, message map[string]any) error {
	body, err := plist.Marshal(message, plist.BinaryFormat)
	if err != nil {
		return err
	}
	var lenBuf [4]byte
	binary.LittleEndian.PutUint32(lenBuf[:], uint32(len(body)))
	_ = conn.SetWriteDeadline(time.Now().Add(10 * time.Second))
	defer conn.SetWriteDeadline(time.Time{})
	if _, err := conn.Write(lenBuf[:]); err != nil {
		return err
	}
	_, err = conn.Write(body)
	return err
}

func recvATCPlist(conn net.Conn, timeout time.Duration) (map[string]any, error) {
	_ = conn.SetReadDeadline(time.Now().Add(timeout))
	defer conn.SetReadDeadline(time.Time{})
	var lenBuf [4]byte
	if _, err := io.ReadFull(conn, lenBuf[:]); err != nil {
		var ne net.Error
		if errors.As(err, &ne) && ne.Timeout() {
			return nil, nil
		}
		return nil, err
	}
	size := binary.LittleEndian.Uint32(lenBuf[:])
	if size == 0 || size > 16*1024*1024 {
		return nil, fmt.Errorf("ATC 响应大小异常 (%d)", size)
	}
	body := make([]byte, size)
	if _, err := io.ReadFull(conn, body); err != nil {
		return nil, err
	}
	var out map[string]any
	if _, err := plist.Unmarshal(body, &out); err != nil {
		return nil, err
	}
	return out, nil
}

func atcRequestKeybagSync(ctx context.Context, lockdown *LockdownClient, grappa []byte) (net.Conn, []byte, error) {
	conn, err := lockdown.StartService("com.apple.atc")
	if err != nil {
		return nil, nil, err
	}
	defer watchCancelConn(ctx.Done(), conn)()
	for i := 0; i < 10; i++ {
		reply, recvErr := recvATCPlist(conn, 4*time.Second)
		if recvErr != nil {
			conn.Close()
			return nil, nil, fmt.Errorf("读取设备 ATC 初始状态失败：%w", recvErr)
		}
		if reply == nil {
			break
		}
		if cmd, _ := reply["Command"].(string); cmd == "SyncAllowed" {
			break
		}
	}

	request := map[string]any{
		"Command": "RequestingSync",
		"Session": uint64(1),
		"Params": map[string]any{
			"HostInfo": map[string]any{
				"SyncHostName":      "pc",
				"SyncedDataclasses": []any{},
				"Version":           "12.6.0.100",
				"Grappa":            grappa,
				"LibraryID":         "5AC547BA5322B210",
			},
			"Dataclasses":      []string{"Keybag"},
			"DataclassAnchors": map[string]any{},
		},
	}
	if err := ctx.Err(); err != nil {
		conn.Close()
		return nil, nil, err
	}
	if err := sendATCPlist(conn, request); err != nil {
		conn.Close()
		return nil, nil, fmt.Errorf("发送 ATC RequestingSync 失败：%w", err)
	}

	var ready map[string]any
	for i := 0; i < 12; i++ {
		reply, recvErr := recvATCPlist(conn, 6*time.Second)
		if recvErr != nil {
			conn.Close()
			return nil, nil, fmt.Errorf("等待设备 ReadyForSync 失败：%w", recvErr)
		}
		if reply == nil {
			break
		}
		cmd, _ := reply["Command"].(string)
		if cmd == "ReadyForSync" {
			ready = reply
			break
		}
		if cmd == "SyncFailed" || cmd == "SyncFinished" {
			conn.Close()
			return nil, nil, fmt.Errorf("设备 ATC 提前终止同步会话 (%s)", cmd)
		}
	}
	if ready == nil {
		conn.Close()
		return nil, nil, errors.New("设备未响应 ReadyForSync，请确认设备已解锁且未正在与 Finder / iTunes 同步。")
	}
	params, _ := ready["Params"].(map[string]any)
	devInfo, _ := params["DeviceInfo"].(map[string]any)
	readyGrappa, _ := devInfo["Grappa"].([]byte)
	if len(readyGrappa) == 0 {
		conn.Close()
		return nil, nil, errors.New("设备 ReadyForSync 缺少 DeviceInfo.Grappa")
	}
	return conn, readyGrappa, nil
}

func atcFinishMetadataSync(conn net.Conn) error {
	finish := map[string]any{
		"Command": "FinishedSyncingMetadata",
		"Session": uint64(1),
		"Params": map[string]any{
			"SyncTypes": map[string]any{
				"VoiceMemo": uint64(1),
				"Ringtone":  uint64(1),
				"Media":     uint64(1),
			},
			"DataclassAnchors": map[string]any{
				"Data":  "0",
				"Book":  "0",
				"Media": "0",
			},
		},
	}
	if err := sendATCPlist(conn, finish); err != nil {
		return fmt.Errorf("发送 ATC FinishedSyncingMetadata 失败：%w", err)
	}
	for i := 0; i < 5; i++ {
		reply, err := recvATCPlist(conn, 3*time.Second)
		if err != nil || reply == nil {
			break
		}
		if cmd, _ := reply["Command"].(string); cmd == "SyncFinished" {
			break
		}
	}
	return nil
}

type airFairDeviceMarker struct {
	UDID        string   `plist:"UDID"`
	Provider    string   `plist:"Provider,omitempty"`
	Selector    string   `plist:"Selector"`
	Selectors   []string `plist:"Selectors,omitempty"`
	AuthNumbers string   `plist:"AuthNumbers,omitempty"`
	SyncedAt    string   `plist:"SyncedAt"`
}

func appendUniqueSelector(list []string, sel string) []string {
	clean := strings.ToLower(strings.TrimSpace(sel))
	if clean == "" {
		return list
	}
	for _, existing := range list {
		if existing == clean {
			return list
		}
	}
	return append(list, clean)
}

func writeDeviceAirFairMarker(ctx context.Context, afc *AFCClient, udid string, provider AirFairProviderSpec, authNumbers string) error {
	var selectors []string
	if data, err := afc.ReadFile(airFairMarkerPath); err == nil && len(data) > 0 {
		var existing airFairDeviceMarker
		if _, pErr := plist.Unmarshal(data, &existing); pErr == nil && sameUDID(existing.UDID, udid) {
			for _, s := range existing.Selectors {
				selectors = appendUniqueSelector(selectors, s)
			}
			selectors = appendUniqueSelector(selectors, existing.Selector)
		}
	}
	selectors = appendUniqueSelector(selectors, provider.Selector)

	if err := ctx.Err(); err != nil {
		return err
	}
	_ = afc.MakeDir(airFairMarkerDir1)
	_ = afc.MakeDir(airFairMarkerDir2)
	payload, err := plist.Marshal(airFairDeviceMarker{
		UDID:        normalizeUDID(udid),
		Provider:    provider.ID,
		Selector:    provider.Selector,
		Selectors:   selectors,
		AuthNumbers: authNumbers,
		SyncedAt:    time.Now().UTC().Format(time.RFC3339),
	}, plist.XMLFormat)
	if err != nil {
		return err
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	return afc.WriteFile(airFairMarkerPath, payload)
}

type AirFairMarkerState string

const (
	AirFairStateSynced   AirFairMarkerState = "synced"
	AirFairStateUnsynced AirFairMarkerState = "unsynced"
	AirFairStateUnknown  AirFairMarkerState = "unknown"
)

func isAFCNotFound(err error) bool {
	var ae *afcError
	return errors.As(err, &ae) && ae.code == afcErrObjectNotFound
}

func inspectDeviceAirFairState(afc *AFCClient, currentUDID string) (AirFairMarkerState, []string, []string) {
	if afc == nil {
		return AirFairStateUnknown, nil, nil
	}
	hadReadError := false
	var selectors []string

	if data, err := afc.ReadFile(airFairMarkerPath); err == nil {
		if len(data) > 0 {
			var marker airFairDeviceMarker
			if _, pErr := plist.Unmarshal(data, &marker); pErr == nil && marker.UDID != "" {
				if sameUDID(marker.UDID, currentUDID) {
					for _, s := range marker.Selectors {
						selectors = appendUniqueSelector(selectors, s)
					}
					if marker.Selector != "" {
						selectors = appendUniqueSelector(selectors, marker.Selector)
					} else if strings.EqualFold(marker.Provider, AirFairProviderI4) {
						selectors = appendUniqueSelector(selectors, AirFairSelectorA775)
					} else {
						selectors = appendUniqueSelector(selectors, AirFairSelectorC1F2)
					}
				}
			}
		}
	} else if !isAFCNotFound(err) {
		hadReadError = true
	}

	if data, err := afc.ReadFile(threeUAccPath); err == nil {
		if len(data) > 0 {
			var accUDID, accAuth string
			for _, line := range strings.Split(string(data), "\n") {
				fields := strings.Fields(strings.TrimSpace(line))
				if len(fields) >= 2 {
					switch strings.ToLower(fields[0]) {
					case "udid":
						accUDID = fields[1]
					case "auth":
						accAuth = fields[1]
					}
				}
			}
			if accUDID != "" {
				if sameUDID(accUDID, currentUDID) {
					selectors = appendUniqueSelector(selectors, AirFairSelectorC1F2)
				}
			} else if accAuth != "" {
				selectors = appendUniqueSelector(selectors, AirFairSelectorC1F2)
			}
		}
	} else if !isAFCNotFound(err) {
		hadReadError = true
	}

	if len(selectors) > 0 {
		var providers []string
		for _, sel := range selectors {
			if p := providerForSelector(sel); p != "" {
				exists := false
				for _, ep := range providers {
					if ep == p {
						exists = true
						break
					}
				}
				if !exists {
					providers = append(providers, p)
				}
			}
		}
		return AirFairStateSynced, selectors, providers
	}
	if hadReadError {
		return AirFairStateUnknown, nil, nil
	}
	return AirFairStateUnsynced, nil, nil
}

func checkDeviceAirFairState(afc *AFCClient, currentUDID string) AirFairMarkerState {
	state, _, _ := inspectDeviceAirFairState(afc, currentUDID)
	return state
}

func checkDeviceAirFairSynced(afc *AFCClient, currentUDID string) bool {
	return checkDeviceAirFairState(afc, currentUDID) == AirFairStateSynced
}

func runAirFairSync(ctx context.Context, lockdown *LockdownClient, providerName string, serverOverride string, emit progressFunc) (AirFairSyncOutcome, error) {
	var outcome AirFairSyncOutcome
	if err := ctx.Err(); err != nil {
		return outcome, err
	}
	defer watchCancelConn(ctx.Done(), lockdown.conn)()
	provider, err := resolveAirFairProvider(providerName)
	if err != nil {
		return outcome, err
	}
	started := time.Now()
	udid := normalizeUDID(lockdown.dev.SerialNumber)
	devName := lockdown.GetString("", "DeviceName")
	if devName == "" {
		devName = "iOS 设备"
	}

	emit("sync", fmt.Sprintf("正在向 %s 服务请求握手 (Step 2)", provider.DisplayName), 1, 6)
	httpClient, endpoint, step2Val, grappa, err := airFairStep2(ctx, udid, provider, serverOverride)
	if err != nil {
		return outcome, err
	}

	emit("sync", "正在启动设备 ATC Keybag 同步会话", 2, 6)
	if err := ctx.Err(); err != nil {
		return outcome, err
	}
	atcConn, readyGrappa, err := atcRequestKeybagSync(ctx, lockdown, grappa)
	if err != nil {
		return outcome, err
	}
	defer atcConn.Close()
	defer watchCancelConn(ctx.Done(), atcConn)()

	emit("sync", "正在读取设备 afsync.rq 与 FairPlay 证书", 3, 6)
	if err := ctx.Err(); err != nil {
		return outcome, err
	}
	afc, err := startAFC(lockdown)
	if err != nil {
		return outcome, err
	}
	defer afc.Close()
	defer watchCancelConn(ctx.Done(), afc.conn)()

	rq, err := afc.ReadFile("/AirFair/sync/afsync.rq")
	if err != nil {
		return outcome, fmt.Errorf("读取 /AirFair/sync/afsync.rq 失败：%w", err)
	}
	rqSig, err := afc.ReadFile("/AirFair/sync/afsync.rq.sig")
	if err != nil {
		return outcome, fmt.Errorf("读取 /AirFair/sync/afsync.rq.sig 失败：%w", err)
	}
	fpInfo, err := lockdown.GetFairPlayInfo()
	if err != nil {
		return outcome, err
	}

	emit("sync", fmt.Sprintf("正在请求 %s Keybag 授权数据 (Step 3)", provider.DisplayName), 4, 6)
	region, err := buildStep3Region(fpInfo, step2Val, stripUDIDDashes(udid), readyGrappa, rq, rqSig)
	if err != nil {
		return outcome, err
	}
	rs, rsSig, numbers, err := airFairStep3(ctx, httpClient, endpoint, region)
	if err != nil {
		return outcome, err
	}

	emit("sync", "正在将 afsync.rs 授权写入设备", 5, 6)
	if err := ctx.Err(); err != nil {
		return outcome, err
	}
	if err := afc.WriteFile("/AirFair/sync/afsync.rs", rs); err != nil {
		return outcome, fmt.Errorf("写入 /AirFair/sync/afsync.rs 失败：%w", err)
	}
	if err := ctx.Err(); err != nil {
		return outcome, err
	}
	if err := afc.WriteFile("/AirFair/sync/afsync.rs.sig", rsSig); err != nil {
		return outcome, fmt.Errorf("写入 /AirFair/sync/afsync.rs.sig 失败：%w", err)
	}

	emit("sync", "正在完成设备 Keybag 元数据同步", 6, 6)
	if err := ctx.Err(); err != nil {
		return outcome, err
	}
	if err := atcFinishMetadataSync(atcConn); err != nil {
		return outcome, err
	}
	if err := ctx.Err(); err != nil {
		return outcome, err
	}
	_ = writeDeviceAirFairMarker(ctx, afc, udid, provider, numbers)

	if err := ctx.Err(); err != nil {
		return outcome, err
	}
	return AirFairSyncOutcome{
		UDID:        udid,
		DeviceName:  devName,
		Provider:    provider.ID,
		Selector:    provider.Selector,
		Endpoint:    endpoint,
		RQBytes:     len(rq),
		RSBytes:     len(rs),
		RSSigBytes:  len(rsSig),
		AuthNumbers: numbers,
		ElapsedMS:   time.Since(started).Milliseconds(),
	}, nil
}
