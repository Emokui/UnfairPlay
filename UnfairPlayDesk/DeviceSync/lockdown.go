package main

import (
	"crypto/tls"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"time"

	"howett.net/plist"
)

type LockdownClient struct {
	dev       MuxDevice
	pair      *PairRecord
	tlsConfig *tls.Config
	conn      net.Conn
	sessionID string
}

type FairPlayDeviceInfo struct {
	DeviceType     uint32
	KeyTypeSupport uint32
	Certificate    []byte
}

func sendBigEndianXMLPlist(conn net.Conn, value any, timeout time.Duration) error {
	body, err := plist.Marshal(value, plist.XMLFormat)
	if err != nil {
		return err
	}
	if timeout > 0 {
		_ = conn.SetWriteDeadline(time.Now().Add(timeout))
		defer conn.SetWriteDeadline(time.Time{})
	}
	var lenBuf [4]byte
	binary.BigEndian.PutUint32(lenBuf[:], uint32(len(body)))
	if _, err := conn.Write(lenBuf[:]); err != nil {
		return err
	}
	_, err = conn.Write(body)
	return err
}

func recvBigEndianPlist(conn net.Conn, timeout time.Duration) (map[string]any, error) {
	if timeout > 0 {
		_ = conn.SetReadDeadline(time.Now().Add(timeout))
		defer conn.SetReadDeadline(time.Time{})
	}
	var lenBuf [4]byte
	if _, err := io.ReadFull(conn, lenBuf[:]); err != nil {
		return nil, err
	}
	size := binary.BigEndian.Uint32(lenBuf[:])
	if size == 0 || size > 32*1024*1024 {
		return nil, fmt.Errorf("lockdown 响应大小异常 (%d)", size)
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

func buildPairTLSConfig(pair *PairRecord) (*tls.Config, error) {
	if pair == nil || len(pair.HostCertificate) == 0 || len(pair.HostPrivateKey) == 0 {
		return nil, errors.New("配对记录缺少主机证书或私钥，请重新信任配对设备。")
	}
	cert, err := tls.X509KeyPair(pair.HostCertificate, pair.HostPrivateKey)
	if err != nil {
		return nil, fmt.Errorf("加载配对 TLS 证书失败：%w", err)
	}
	return &tls.Config{
		Certificates:       []tls.Certificate{cert},
		InsecureSkipVerify: true,
		MinVersion:         tls.VersionTLS10,
	}, nil
}

func translateLockdownError(code string) error {
	switch code {
	case "PasswordProtected":
		return errors.New("设备当前处于锁屏保护状态，请先解锁 iPhone / iPad 屏幕后重试。")
	case "InvalidHostID":
		return errors.New("设备上的信任配对已失效，请重新插拔数据线并在设备上重新轻点“信任此电脑”。")
	case "PairingDialogResponsePending":
		return errors.New("设备正在等待确认信任，请在 iPhone / iPad 屏幕上轻点“信任”并输入锁屏密码。")
	case "UserDeniedPairing":
		return errors.New("设备拒绝了信任请求，请重新连接并选择“信任”。")
	case "InvalidService":
		return errors.New("设备不支持所请求的同步服务。")
	default:
		return fmt.Errorf("设备 lockdownd 返回错误：%s", code)
	}
}

func dialLockdown(dev MuxDevice, startSession bool) (*LockdownClient, error) {
	rawConn, err := connectMuxPort(dev, lockdownPort)
	if err != nil {
		return nil, err
	}
	client := &LockdownClient{dev: dev, conn: rawConn}
	if !startSession {
		return client, nil
	}
	pair, err := readPairRecord(dev.SerialNumber)
	if err != nil {
		rawConn.Close()
		return nil, err
	}
	tlsCfg, err := buildPairTLSConfig(pair)
	if err != nil {
		rawConn.Close()
		return nil, err
	}
	client.pair = pair
	client.tlsConfig = tlsCfg

	reply, err := client.request(map[string]any{
		"Label":      "UnfairPlay",
		"Request":    "StartSession",
		"HostID":     pair.HostID,
		"SystemBUID": pair.SystemBUID,
	})
	if err != nil {
		rawConn.Close()
		return nil, err
	}
	client.sessionID, _ = reply["SessionID"].(string)
	if enableSSL, _ := reply["EnableSessionSSL"].(bool); enableSSL {
		tlsConn := tls.Client(rawConn, tlsCfg)
		_ = tlsConn.SetDeadline(time.Now().Add(10 * time.Second))
		if err := tlsConn.Handshake(); err != nil {
			rawConn.Close()
			return nil, fmt.Errorf("与设备建立加密 Lockdown 会话失败：%w", err)
		}
		_ = tlsConn.SetDeadline(time.Time{})
		client.conn = tlsConn
	}
	return client, nil
}

func (c *LockdownClient) Close() error {
	if c == nil || c.conn == nil {
		return nil
	}
	if c.sessionID != "" {
		_ = sendBigEndianXMLPlist(c.conn, map[string]any{
			"Label":     "UnfairPlay",
			"Request":   "StopSession",
			"SessionID": c.sessionID,
		}, 2*time.Second)
		c.sessionID = ""
	}
	err := c.conn.Close()
	c.conn = nil
	return err
}

func (c *LockdownClient) request(req map[string]any) (map[string]any, error) {
	if err := sendBigEndianXMLPlist(c.conn, req, 10*time.Second); err != nil {
		return nil, err
	}
	reply, err := recvBigEndianPlist(c.conn, 10*time.Second)
	if err != nil {
		return nil, err
	}
	if errCode, _ := reply["Error"].(string); errCode != "" {
		return nil, translateLockdownError(errCode)
	}
	return reply, nil
}

func (c *LockdownClient) GetValue(domain, key string) (any, error) {
	req := map[string]any{
		"Label":   "UnfairPlay",
		"Request": "GetValue",
	}
	if domain != "" {
		req["Domain"] = domain
	}
	if key != "" {
		req["Key"] = key
	}
	reply, err := c.request(req)
	if err != nil {
		return nil, err
	}
	return reply["Value"], nil
}

func (c *LockdownClient) GetString(domain, key string) string {
	v, err := c.GetValue(domain, key)
	if err != nil {
		return ""
	}
	s, _ := v.(string)
	return s
}

func toUint32(v any) (uint32, bool) {
	switch n := v.(type) {
	case uint64:
		return uint32(n), true
	case int64:
		return uint32(n), true
	case int:
		return uint32(n), true
	case uint32:
		return n, true
	}
	return 0, false
}

func (c *LockdownClient) GetFairPlayInfo() (FairPlayDeviceInfo, error) {
	var info FairPlayDeviceInfo
	raw, err := c.GetValue("com.apple.mobile.iTunes", "")
	domainMap, _ := raw.(map[string]any)
	if err != nil || domainMap == nil {
		domainMap = map[string]any{}
	}
	getField := func(key string) (any, error) {
		if v, ok := domainMap[key]; ok && v != nil {
			return v, nil
		}
		return c.GetValue("com.apple.mobile.iTunes", key)
	}
	devTypeVal, err := getField("FairPlayDeviceType")
	if err != nil {
		return info, fmt.Errorf("读取设备 FairPlayDeviceType 失败：%w", err)
	}
	dt, ok := toUint32(devTypeVal)
	if !ok {
		return info, errors.New("设备未返回有效的 FairPlayDeviceType")
	}
	keySuppVal, err := getField("KeyTypeSupportVersion")
	if err != nil {
		return info, fmt.Errorf("读取设备 KeyTypeSupportVersion 失败：%w", err)
	}
	ks, ok := toUint32(keySuppVal)
	if !ok {
		return info, errors.New("设备未返回有效的 KeyTypeSupportVersion")
	}
	certVal, err := getField("FairPlayCertificate")
	if err != nil {
		return info, fmt.Errorf("读取设备 FairPlayCertificate 失败：%w", err)
	}
	cert, _ := certVal.([]byte)
	if len(cert) == 0 {
		return info, errors.New("设备未返回有效的 FairPlayCertificate")
	}
	return FairPlayDeviceInfo{
		DeviceType:     dt,
		KeyTypeSupport: ks,
		Certificate:    cert,
	}, nil
}

func (c *LockdownClient) StartService(serviceName string) (net.Conn, error) {
	reply, err := c.request(map[string]any{
		"Label":   "UnfairPlay",
		"Request": "StartService",
		"Service": serviceName,
	})
	if err != nil {
		return nil, fmt.Errorf("启动设备服务 %s 失败：%w", serviceName, err)
	}
	port32, ok := toUint32(reply["Port"])
	if !ok || port32 == 0 || port32 > 65535 {
		return nil, fmt.Errorf("设备服务 %s 返回了无效端口", serviceName)
	}
	serviceConn, err := connectMuxPort(c.dev, uint16(port32))
	if err != nil {
		return nil, err
	}
	if enableSSL, _ := reply["EnableServiceSSL"].(bool); enableSSL {
		if c.tlsConfig == nil {
			serviceConn.Close()
			return nil, errors.New("服务要求 SSL，但当前缺少配对 TLS 配置")
		}
		tlsConn := tls.Client(serviceConn, c.tlsConfig)
		_ = tlsConn.SetDeadline(time.Now().Add(10 * time.Second))
		if err := tlsConn.Handshake(); err != nil {
			serviceConn.Close()
			return nil, fmt.Errorf("设备服务 %s TLS 握手失败：%w", serviceName, err)
		}
		_ = tlsConn.SetDeadline(time.Time{})
		return tlsConn, nil
	}
	return serviceConn, nil
}
