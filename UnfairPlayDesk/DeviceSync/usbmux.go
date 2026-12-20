package main

import (
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"strconv"
	"strings"
	"time"

	"howett.net/plist"
)

const (
	defaultUSBMuxSocket = "/var/run/usbmuxd"
	usbmuxVersion       = 1
	usbmuxTypePlist     = 8
	lockdownPort        = 62078
)

type MuxDevice struct {
	DeviceID       int
	SerialNumber   string
	ConnectionType string // "USB" or "Network"
	NetworkAddress []byte
	HasUSB         bool
	HasNetwork     bool
}

type PairRecord struct {
	HostID            string `plist:"HostID"`
	SystemBUID        string `plist:"SystemBUID"`
	HostCertificate   []byte `plist:"HostCertificate"`
	HostPrivateKey    []byte `plist:"HostPrivateKey"`
	RootCertificate   []byte `plist:"RootCertificate"`
	DeviceCertificate []byte `plist:"DeviceCertificate"`
}

func usbmuxSocketPath() string {
	if override := strings.TrimSpace(os.Getenv("USBMUXD_SOCKET_ADDRESS")); override != "" {
		return override
	}
	return defaultUSBMuxSocket
}

func normalizeUDID(value string) string {
	v := strings.TrimSpace(value)
	if !strings.Contains(v, "-") && len(v) == 24 {
		return v[:8] + "-" + v[8:]
	}
	return v
}

func stripUDIDDashes(value string) string {
	return strings.ReplaceAll(strings.TrimSpace(value), "-", "")
}

func sameUDID(a, b string) bool {
	return strings.EqualFold(stripUDIDDashes(a), stripUDIDDashes(b))
}

func htons(port uint16) int {
	return int(((port & 0xff) << 8) | ((port >> 8) & 0xff))
}

var usbmuxDialFunc = func() (net.Conn, error) {
	return net.DialTimeout("unix", usbmuxSocketPath(), 5*time.Second)
}

func dialUSBMux() (net.Conn, error) {
	conn, err := usbmuxDialFunc()
	if err != nil {
		return nil, fmt.Errorf("无法连接到系统 usbmuxd 服务 (%s)：%w", usbmuxSocketPath(), err)
	}
	return conn, nil
}

func sendUSBMuxPlist(conn net.Conn, tag uint32, message map[string]any) error {
	if _, ok := message["BundleID"]; !ok {
		message["BundleID"] = "local.unfairplay.desk"
		message["ClientVersionString"] = "UnfairPlayDesk"
		message["ProgName"] = "UnfairPlay"
		message["kLibUSBMuxVersion"] = uint64(3)
	}
	body, err := plist.Marshal(message, plist.XMLFormat)
	if err != nil {
		return err
	}
	header := make([]byte, 16)
	binary.LittleEndian.PutUint32(header[0:4], uint32(16+len(body)))
	binary.LittleEndian.PutUint32(header[4:8], usbmuxVersion)
	binary.LittleEndian.PutUint32(header[8:12], usbmuxTypePlist)
	binary.LittleEndian.PutUint32(header[12:16], tag)
	_ = conn.SetWriteDeadline(time.Now().Add(8 * time.Second))
	if _, err := conn.Write(header); err != nil {
		return err
	}
	_, err = conn.Write(body)
	return err
}

func recvUSBMuxPlist(conn net.Conn) (map[string]any, error) {
	_ = conn.SetReadDeadline(time.Now().Add(8 * time.Second))
	header := make([]byte, 16)
	if _, err := io.ReadFull(conn, header); err != nil {
		return nil, err
	}
	totalLen := binary.LittleEndian.Uint32(header[0:4])
	if totalLen < 16 || totalLen > 16*1024*1024 {
		return nil, fmt.Errorf("usbmuxd 响应长度异常 (%d)", totalLen)
	}
	body := make([]byte, totalLen-16)
	if _, err := io.ReadFull(conn, body); err != nil {
		return nil, err
	}
	var out map[string]any
	if _, err := plist.Unmarshal(body, &out); err != nil {
		return nil, err
	}
	return out, nil
}

func usbmuxNumber(reply map[string]any) (int64, bool) {
	raw, ok := reply["Number"]
	if !ok {
		return 0, false
	}
	switch v := raw.(type) {
	case uint64:
		return int64(v), true
	case int64:
		return v, true
	case int:
		return int64(v), true
	}
	return 0, false
}

func listMuxDevices() ([]MuxDevice, error) {
	conn, err := dialUSBMux()
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	if err := sendUSBMuxPlist(conn, 1, map[string]any{"MessageType": "ListDevices"}); err != nil {
		return nil, err
	}
	reply, err := recvUSBMuxPlist(conn)
	if err != nil {
		return nil, err
	}
	rawList, _ := reply["DeviceList"].([]any)
	bySerial := make(map[string]*MuxDevice)
	var order []string
	for _, entry := range rawList {
		item, ok := entry.(map[string]any)
		if !ok {
			continue
		}
		props, _ := item["Properties"].(map[string]any)
		if props == nil {
			continue
		}
		serial, _ := props["SerialNumber"].(string)
		if serial == "" {
			continue
		}
		var devID int
		switch v := item["DeviceID"].(type) {
		case uint64:
			devID = int(v)
		case int64:
			devID = int(v)
		case int:
			devID = v
		}
		connType, _ := props["ConnectionType"].(string)
		if connType == "" {
			connType = "USB"
		}
		netAddr, _ := props["NetworkAddress"].([]byte)
		key := strings.ToLower(stripUDIDDashes(serial))
		existing, exists := bySerial[key]
		if !exists {
			existing = &MuxDevice{
				DeviceID:       devID,
				SerialNumber:   serial,
				ConnectionType: connType,
				NetworkAddress: netAddr,
				HasUSB:         strings.EqualFold(connType, "USB"),
				HasNetwork:     strings.EqualFold(connType, "Network"),
			}
			bySerial[key] = existing
			order = append(order, key)
			continue
		}
		if strings.EqualFold(connType, "USB") {
			existing.HasUSB = true
			existing.DeviceID = devID
			existing.ConnectionType = "USB"
		} else if strings.EqualFold(connType, "Network") {
			existing.HasNetwork = true
			if len(existing.NetworkAddress) == 0 {
				existing.NetworkAddress = netAddr
			}
		}
	}
	result := make([]MuxDevice, 0, len(order))
	for _, k := range order {
		result = append(result, *bySerial[k])
	}
	return result, nil
}

func resolveMuxDevice(targetUDID string) (MuxDevice, error) {
	devices, err := listMuxDevices()
	if err != nil {
		return MuxDevice{}, err
	}
	if len(devices) == 0 {
		return MuxDevice{}, errors.New("未检测到已连接的 iPhone 或 iPad。请通过数据线连接设备并解锁屏幕。")
	}
	if strings.TrimSpace(targetUDID) != "" {
		for _, dev := range devices {
			if sameUDID(dev.SerialNumber, targetUDID) {
				return dev, nil
			}
		}
		return MuxDevice{}, fmt.Errorf("未找到指定设备 (%s)，请确认设备已连接。", normalizeUDID(targetUDID))
	}
	for _, dev := range devices {
		if dev.HasUSB {
			return dev, nil
		}
	}
	return devices[0], nil
}

func readSystemBUID() string {
	conn, err := dialUSBMux()
	if err != nil {
		return ""
	}
	defer conn.Close()
	if err := sendUSBMuxPlist(conn, 1, map[string]any{"MessageType": "ReadBUID"}); err != nil {
		return ""
	}
	reply, err := recvUSBMuxPlist(conn)
	if err != nil {
		return ""
	}
	buid, _ := reply["BUID"].(string)
	return buid
}

func readPairRecord(serial string) (*PairRecord, error) {
	candidates := []string{serial, normalizeUDID(serial)}
	var lastCode int64
	for _, candidate := range candidates {
		if candidate == "" {
			continue
		}
		conn, err := dialUSBMux()
		if err != nil {
			return nil, err
		}
		err = sendUSBMuxPlist(conn, 1, map[string]any{
			"MessageType":  "ReadPairRecord",
			"PairRecordID": candidate,
		})
		if err != nil {
			conn.Close()
			return nil, err
		}
		reply, err := recvUSBMuxPlist(conn)
		conn.Close()
		if err != nil {
			return nil, err
		}
		if code, ok := usbmuxNumber(reply); ok && code != 0 {
			lastCode = code
			continue
		}
		data, _ := reply["PairRecordData"].([]byte)
		if len(data) == 0 {
			continue
		}
		var record PairRecord
		if _, err := plist.Unmarshal(data, &record); err != nil {
			return nil, fmt.Errorf("解析设备配对记录失败：%w", err)
		}
		if record.SystemBUID == "" {
			record.SystemBUID = readSystemBUID()
		}
		return &record, nil
	}
	_ = lastCode
	return nil, errors.New("设备尚未与这台 Mac 建立信任配对。请解锁 iPhone / iPad，通过 USB 连接并在手机弹窗中轻点“信任此电脑”。")
}

func parseDarwinSockaddr(raw []byte) (string, error) {
	if len(raw) < 2 {
		return "", errors.New("无线设备缺少网络地址信息")
	}
	// macOS sockaddr: raw[0] = sa_len, raw[1] = sa_family (AF_INET=2, AF_INET6=30).
	// Linux/BSD fallback if raw[0] is AF_INET directly when sa_len omitted.
	family := raw[1]
	if family == 0 && (raw[0] == 2 || raw[0] == 10 || raw[0] == 30) {
		family = raw[0]
	}
	switch family {
	case 2: // AF_INET
		if len(raw) < 8 {
			return "", errors.New("无线设备 IPv4 地址长度不足")
		}
		return net.IP(raw[4:8]).String(), nil
	case 30, 10: // AF_INET6 (macOS=30, Linux=10)
		if len(raw) < 28 {
			return "", errors.New("无线设备 IPv6 地址长度不足")
		}
		ip := net.IP(raw[8:24])
		scopeID := binary.LittleEndian.Uint32(raw[24:28])
		if scopeID != 0 && ip.IsLinkLocalUnicast() {
			if iface, err := net.InterfaceByIndex(int(scopeID)); err == nil && iface != nil && iface.Name != "" {
				return ip.String() + "%" + iface.Name, nil
			}
			return fmt.Sprintf("%s%%%d", ip.String(), scopeID), nil
		}
		return ip.String(), nil
	default:
		return "", fmt.Errorf("不支持的无线设备地址族 (%d)", family)
	}
}

func connectMuxPort(dev MuxDevice, port uint16) (net.Conn, error) {
	if !dev.HasUSB && dev.HasNetwork {
		host, err := parseDarwinSockaddr(dev.NetworkAddress)
		if err != nil {
			return nil, err
		}
		addr := net.JoinHostPort(host, strconv.Itoa(int(port)))
		conn, err := net.DialTimeout("tcp", addr, 8*time.Second)
		if err != nil {
			return nil, fmt.Errorf("无法通过局域网连接设备 (%s)：%w", addr, err)
		}
		_ = conn.SetDeadline(time.Time{})
		return conn, nil
	}
	conn, err := dialUSBMux()
	if err != nil {
		return nil, err
	}
	if err := sendUSBMuxPlist(conn, 2, map[string]any{
		"MessageType": "Connect",
		"DeviceID":    dev.DeviceID,
		"PortNumber":  htons(port),
	}); err != nil {
		conn.Close()
		return nil, err
	}
	reply, err := recvUSBMuxPlist(conn)
	if err != nil {
		conn.Close()
		return nil, err
	}
	if code, ok := usbmuxNumber(reply); !ok || code != 0 {
		conn.Close()
		return nil, fmt.Errorf("连接设备端口 %d 被拒绝 (错误码 %d)", port, code)
	}
	_ = conn.SetDeadline(time.Time{})
	return conn, nil
}
