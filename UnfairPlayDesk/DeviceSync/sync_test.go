package main

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/binary"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"howett.net/plist"
)

func TestCRC16XMODEMAndAirFairPacks(t *testing.T) {
	// Standard CRC-16/XMODEM check vector: "123456789" -> 0x31C3
	if got := crc16XMODEM([]byte("123456789")); got != 0x31C3 {
		t.Fatalf("crc16XMODEM(\"123456789\") = %#x, want 0x31c3", got)
	}
	payload := []byte("000081500011223344556677")
	pack := makeAirFairPack(payload, packKindStep2Req)
	kind, crc, parsed, err := parseAirFairPack(pack)
	if err != nil {
		t.Fatalf("parseAirFairPack: %v", err)
	}
	if kind != packKindStep2Req || crc != crc16XMODEM(payload) || !bytes.Equal(parsed, payload) {
		t.Fatalf("round-trip mismatch: kind=%#x crc=%#x", kind, crc)
	}

	// Error code 0xC9 packet (12-byte and short 6-byte forms, plus standard 0x64C9 framed packet)
	errPack := make([]byte, 12)
	binary.LittleEndian.PutUint32(errPack[0:4], airFairMagic)
	errPack[4] = 0xC9
	errPack[5] = 0x07
	if _, _, _, err := parseAirFairPack(errPack); err == nil || !strings.Contains(err.Error(), "0x7") {
		t.Fatalf("expected 0xC9 error code 0x7, got %v", err)
	}
	shortErrPack := []byte{0x91, 0x78, 0x46, 0x35, 0xC9, 0x12}
	if _, _, _, err := parseAirFairPack(shortErrPack); err == nil || !strings.Contains(err.Error(), "0x12") {
		t.Fatalf("expected short 0xC9 error code 0x12, got %v", err)
	}
	framedErrPack := makeAirFairPack([]byte{0x00, 0x19}, packKindStep3Code)
	if _, _, _, err := parseAirFairPack(framedErrPack); err == nil || !strings.Contains(err.Error(), "0x19") {
		t.Fatalf("expected framed 0x64C9 error code 0x19, got %v", err)
	}
}

func TestStep3OverflowBoundsAndSymlinkRejection(t *testing.T) {
	// Malformed Step 3 chunk length >= 0x80000000 must fail cleanly without overflow
	prevTransport := airFairHTTPTransport
	defer func() { airFairHTTPTransport = prevTransport }()

	airFairHTTPTransport = handlerRoundTripper{handler: func(w http.ResponseWriter, _ *http.Request) {
		var bad [4]byte
		binary.LittleEndian.PutUint32(bad[:], 0xFFFFFFFE)
		_, _ = w.Write(makeAirFairPack(bad[:], packKindStep3Resp))
	}}
	client := &http.Client{Transport: airFairHTTPTransport}
	if _, _, _, err := airFairStep3(context.Background(), client, "https://a2-s.3u.com", []byte("req")); err == nil || !strings.Contains(err.Error(), "数据截断") {
		t.Fatalf("expected truncation error for huge uint32 length, got %v", err)
	}

	// Symlink IPA must be rejected by inspectLocalIPA and UploadLocalFile
	tmp := t.TempDir()
	realIPA := buildTestC1F2IPA(t, tmp)
	symlinkIPA := filepath.Join(tmp, "link.ipa")
	if err := os.Symlink(realIPA, symlinkIPA); err != nil {
		t.Fatal(err)
	}
	if _, err := inspectLocalIPA(symlinkIPA); err == nil {
		t.Fatal("expected inspectLocalIPA to reject symlink IPA")
	}
	afc := &AFCClient{}
	if err := afc.UploadLocalFile(symlinkIPA, "/PublicStaging/x.ipa", nil); err == nil {
		t.Fatal("expected UploadLocalFile to reject symlink IPA")
	}
}

func TestNormalizeUDIDAndSockaddr(t *testing.T) {
	if got := normalizeUDID("000081500011223344556677"); got != "00008150-0011223344556677" {
		t.Fatalf("normalizeUDID = %q", got)
	}
	if !sameUDID("00008150-0011223344556677", "000081500011223344556677") {
		t.Fatal("sameUDID failed")
	}
	rawV4 := make([]byte, 16)
	rawV4[0] = 16
	rawV4[1] = 2 // AF_INET
	copy(rawV4[4:8], []byte{192, 168, 1, 42})
	ip, err := parseDarwinSockaddr(rawV4)
	if err != nil || ip != "192.168.1.42" {
		t.Fatalf("parseDarwinSockaddr = %q, %v", ip, err)
	}
}

func generateSelfSignedCertPEM(t *testing.T) ([]byte, []byte, tls.Certificate) {
	t.Helper()
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		Subject:      pkix.Name{CommonName: "MockLockdown"},
		NotBefore:    time.Now().Add(-time.Hour),
		NotAfter:     time.Now().Add(24 * time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature | x509.KeyUsageKeyEncipherment,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &priv.PublicKey, priv)
	if err != nil {
		t.Fatal(err)
	}
	keyDER, err := x509.MarshalECPrivateKey(priv)
	if err != nil {
		t.Fatal(err)
	}
	certPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})
	keyPEM := pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER})
	tlsCert, err := tls.X509KeyPair(certPEM, keyPEM)
	if err != nil {
		t.Fatal(err)
	}
	return certPEM, keyPEM, tlsCert
}

func buildTestPermasignIPA(t *testing.T, dir, filename string, user, key [4]byte) string {
	t.Helper()
	ipaPath := filepath.Join(dir, filename)
	f, err := os.Create(ipaPath)
	if err != nil {
		t.Fatal(err)
	}
	zw := zip.NewWriter(f)
	infoBytes, err := plist.Marshal(map[string]any{
		"CFBundleIdentifier":         "com.example.TestApp",
		"CFBundleDisplayName":        "TestApp",
		"CFBundleShortVersionString": "1.2.3",
	}, plist.XMLFormat)
	if err != nil {
		t.Fatal(err)
	}
	w1, _ := zw.Create("Payload/TestApp.app/Info.plist")
	_, _ = w1.Write(infoBytes)

	atom := func(typ string, p []byte) []byte {
		b := make([]byte, 8+len(p))
		binary.BigEndian.PutUint32(b[:4], uint32(len(b)))
		copy(b[4:8], typ)
		copy(b[8:], p)
		return b
	}
	sinf := atom("sinf", atom("schi", append(atom("user", user[:]), atom("key ", key[:])...)))
	w2, _ := zw.Create("Payload/TestApp.app/SC_Info/TestApp.sinf")
	_, _ = w2.Write(sinf)
	_ = zw.Close()
	_ = f.Close()
	return ipaPath
}

func buildTestC1F2IPA(t *testing.T, dir string) string {
	return buildTestPermasignIPA(t, dir, "TestApp.c1f2.ipa", [4]byte{0xe3, 0xcf, 0xae, 0x50}, [4]byte{0x00, 0x00, 0x00, 0x02})
}

func buildTestA775IPA(t *testing.T, dir string) string {
	return buildTestPermasignIPA(t, dir, "TestApp.a775.ipa", [4]byte{0xa7, 0x75, 0xee, 0xa7}, [4]byte{0x00, 0x00, 0x00, 0x05})
}

type mockIOSHarness struct {
	mu              sync.Mutex
	files           map[string][]byte
	lastInstalled   []byte
	installedApps   map[string]bool
	atcActive       bool
	atcFinished     bool
	failInstall     bool
	hangInstallCh   chan struct{}
	installStarted  chan string
	rejectAFCRemove bool
}

type memHalf struct {
	r       *io.PipeReader
	w       *io.PipeWriter
	readDL  time.Time
	writeDL time.Time
	mu      sync.Mutex
}

type memAddr string

func (a memAddr) Network() string { return "mem" }
func (a memAddr) String() string  { return string(a) }

func newBufferedConnPair() (net.Conn, net.Conn) {
	r1, w1 := io.Pipe()
	r2, w2 := io.Pipe()
	// Wrap writers with async queue so writes up to 1 MiB don't block lockstep handshakes.
	wrap := func(r *io.PipeReader, peerW *io.PipeWriter) *memHalf {
		ch := make(chan []byte, 256)
		go func() {
			for b := range ch {
				if _, err := peerW.Write(b); err != nil {
					return
				}
			}
			_ = peerW.Close()
		}()
		pr, pw := io.Pipe()
		go func() {
			buf := make([]byte, 32*1024)
			for {
				n, err := pr.Read(buf)
				if n > 0 {
					cp := append([]byte(nil), buf[:n]...)
					ch <- cp
				}
				if err != nil {
					close(ch)
					return
				}
			}
		}()
		_ = peerW
		return &memHalf{r: r, w: pw}
	}
	a := wrap(r1, w2)
	b := wrap(r2, w1)
	return a, b
}

func (m *memHalf) Read(b []byte) (int, error) {
	m.mu.Lock()
	dl := m.readDL
	m.mu.Unlock()
	if !dl.IsZero() {
		d := time.Until(dl)
		if d <= 0 {
			return 0, os.ErrDeadlineExceeded
		}
		type res struct {
			n   int
			err error
		}
		ch := make(chan res, 1)
		go func() {
			n, err := m.r.Read(b)
			ch <- res{n, err}
		}()
		select {
		case out := <-ch:
			return out.n, out.err
		case <-time.After(d):
			return 0, os.ErrDeadlineExceeded
		}
	}
	return m.r.Read(b)
}

func (m *memHalf) Write(b []byte) (int, error) { return m.w.Write(b) }
func (m *memHalf) Close() error {
	_ = m.w.Close()
	return m.r.Close()
}
func (m *memHalf) LocalAddr() net.Addr  { return memAddr("local") }
func (m *memHalf) RemoteAddr() net.Addr { return memAddr("remote") }
func (m *memHalf) SetDeadline(t time.Time) error {
	m.mu.Lock()
	m.readDL = t
	m.writeDL = t
	m.mu.Unlock()
	return nil
}
func (m *memHalf) SetReadDeadline(t time.Time) error {
	m.mu.Lock()
	m.readDL = t
	m.mu.Unlock()
	return nil
}
func (m *memHalf) SetWriteDeadline(t time.Time) error {
	m.mu.Lock()
	m.writeDL = t
	m.mu.Unlock()
	return nil
}

func startMockIOSHarness(t *testing.T) (*mockIOSHarness, func() (net.Conn, error)) {
	t.Helper()
	certPEM, keyPEM, serverCert := generateSelfSignedCertPEM(t)
	serverTLS := &tls.Config{Certificates: []tls.Certificate{serverCert}}

	h := &mockIOSHarness{
		files: map[string][]byte{
			"/AirFair/sync/afsync.rq":     bytes.Repeat([]byte{0x42}, 718),
			"/AirFair/sync/afsync.rq.sig": bytes.Repeat([]byte{0x99}, 21),
		},
		installedApps: map[string]bool{},
	}

	const (
		portATC   uint16 = 50101
		portAFC   uint16 = 50102
		portProxy uint16 = 50103
		testUDID         = "00008150-0011223344556677"
	)

	pairBytes, err := plist.Marshal(PairRecord{
		HostID:          "HOST-1234",
		SystemBUID:      "BUID-5678",
		HostCertificate: certPEM,
		HostPrivateKey:  keyPEM,
		RootCertificate: certPEM,
	}, plist.XMLFormat)
	if err != nil {
		t.Fatal(err)
	}

	serveLockdown := func(raw net.Conn) {
		defer raw.Close()
		conn := raw
		for {
			req, err := recvBigEndianPlist(conn, 30*time.Second)
			if err != nil {
				return
			}
			switch req["Request"] {
			case "GetValue":
				domain, _ := req["Domain"].(string)
				key, _ := req["Key"].(string)
				var val any
				if domain == "com.apple.mobile.iTunes" {
					m := map[string]any{
						"FairPlayDeviceType":    uint64(358),
						"KeyTypeSupportVersion": uint64(1004),
						"FairPlayCertificate":   bytes.Repeat([]byte{0xAB}, 128),
					}
					if key != "" {
						val = m[key]
					} else {
						val = m
					}
				} else {
					switch key {
					case "DeviceName":
						val = "Mock iPhone 17 Pro"
					case "ProductType":
						val = "iPhone18,2"
					case "ProductVersion":
						val = "26.0"
					case "BuildVersion":
						val = "24A100"
					}
				}
				_ = sendBigEndianXMLPlist(conn, map[string]any{"Value": val}, 5*time.Second)
			case "StartSession":
				_ = sendBigEndianXMLPlist(conn, map[string]any{
					"EnableSessionSSL": true,
					"SessionID":        "SESS-1",
				}, 5*time.Second)
				tlsConn := tls.Server(conn, serverTLS)
				if err := tlsConn.Handshake(); err != nil {
					return
				}
				conn = tlsConn
			case "StopSession":
				_ = sendBigEndianXMLPlist(conn, map[string]any{}, 5*time.Second)
				return
			case "StartService":
				svc, _ := req["Service"].(string)
				var port uint16
				switch svc {
				case "com.apple.atc":
					port = portATC
				case "com.apple.afc":
					port = portAFC
				case "com.apple.mobile.installation_proxy":
					port = portProxy
				}
				_ = sendBigEndianXMLPlist(conn, map[string]any{
					"Port":             uint64(port),
					"EnableServiceSSL": true,
				}, 5*time.Second)
			}
		}
	}

	serveATC := func(raw net.Conn) {
		tlsConn := tls.Server(raw, serverTLS)
		defer tlsConn.Close()
		if err := tlsConn.Handshake(); err != nil {
			return
		}
		_ = sendATCPlist(tlsConn, map[string]any{"Command": "Capabilities", "Session": uint64(0)})
		_ = sendATCPlist(tlsConn, map[string]any{"Command": "SyncAllowed", "Session": uint64(0)})
		req, err := recvATCPlist(tlsConn, 5*time.Second)
		if err != nil || req == nil || req["Command"] != "RequestingSync" {
			return
		}
		h.mu.Lock()
		h.atcActive = true
		h.mu.Unlock()
		defer func() {
			h.mu.Lock()
			h.atcActive = false
			h.mu.Unlock()
		}()
		_ = sendATCPlist(tlsConn, map[string]any{
			"Command": "ReadyForSync",
			"Session": uint64(1),
			"Params": map[string]any{
				"DeviceInfo": map[string]any{
					"Grappa": bytes.Repeat([]byte{0x5A}, 84),
				},
			},
		})
		fin, err := recvATCPlist(tlsConn, 5*time.Second)
		if err != nil || fin == nil || fin["Command"] != "FinishedSyncingMetadata" {
			return
		}
		h.mu.Lock()
		h.atcFinished = true
		h.mu.Unlock()
		_ = sendATCPlist(tlsConn, map[string]any{"Command": "SyncFinished", "Session": uint64(1)})
	}

	serveAFC := func(raw net.Conn) {
		tlsConn := tls.Server(raw, serverTLS)
		defer tlsConn.Close()
		if err := tlsConn.Handshake(); err != nil {
			return
		}
		afc := &AFCClient{conn: tlsConn}
		handles := map[uint64]string{}
		modes := map[uint64]uint64{}
		var nextHandle uint64 = 1
		replyStatus := func(code uint64) {
			var b [8]byte
			binary.LittleEndian.PutUint64(b[:], code)
			_ = afc.sendPacket(afcOpStatus, b[:], nil)
		}
		for {
			op, hdr, payload, err := afc.recvPacket()
			if err != nil {
				return
			}
			switch op {
			case afcOpGetFileInfo:
				p := strings.TrimRight(string(hdr), "\x00")
				h.mu.Lock()
				data, ok := h.files[p]
				h.mu.Unlock()
				if !ok {
					replyStatus(afcErrObjectNotFound)
					continue
				}
				info := []byte("st_size\x00" + "10\x00st_ifmt\x00S_IFREG\x00")
				_ = data
				_ = afc.sendPacket(afcOpData, nil, info)
			case afcOpMakeDir, afcOpRemovePath:
				if op == afcOpRemovePath {
					p := strings.TrimRight(string(hdr), "\x00")
					h.mu.Lock()
					reject := h.rejectAFCRemove
					if !reject {
						delete(h.files, p)
					}
					h.mu.Unlock()
					if reject {
						replyStatus(1)
						continue
					}
				}
				replyStatus(afcErrSuccess)
			case afcOpFileOpen:
				mode := binary.LittleEndian.Uint64(hdr[0:8])
				p := strings.TrimRight(string(hdr[8:]), "\x00")
				h.mu.Lock()
				_, exists := h.files[p]
				if mode == afcModeReadOnly && !exists {
					h.mu.Unlock()
					replyStatus(afcErrObjectNotFound)
					continue
				}
				if mode == afcModeWriteOnly {
					h.files[p] = nil
				}
				id := nextHandle
				nextHandle++
				handles[id] = p
				modes[id] = mode
				h.mu.Unlock()
				var res [8]byte
				binary.LittleEndian.PutUint64(res[:], id)
				_ = afc.sendPacket(afcOpFileOpenRes, res[:], nil)
			case afcOpFileRead:
				id := binary.LittleEndian.Uint64(hdr[0:8])
				h.mu.Lock()
				data := append([]byte(nil), h.files[handles[id]]...)
				// Return entire file in first read, empty on subsequent
				handles[id] = ""
				h.mu.Unlock()
				_ = afc.sendPacket(afcOpData, nil, data)
			case afcOpFileWrite:
				id := binary.LittleEndian.Uint64(hdr[0:8])
				h.mu.Lock()
				p := handles[id]
				h.files[p] = append(h.files[p], payload...)
				h.mu.Unlock()
				replyStatus(afcErrSuccess)
			case afcOpFileClose:
				id := binary.LittleEndian.Uint64(hdr[0:8])
				delete(handles, id)
				delete(modes, id)
				replyStatus(afcErrSuccess)
			}
		}
	}

	serveProxy := func(raw net.Conn) {
		tlsConn := tls.Server(raw, serverTLS)
		defer tlsConn.Close()
		if err := tlsConn.Handshake(); err != nil {
			return
		}
		req, err := recvBigEndianPlist(tlsConn, 5*time.Second)
		if err != nil {
			return
		}
		switch req["Command"] {
		case "Lookup":
			h.mu.Lock()
			res := map[string]any{}
			for k, v := range h.installedApps {
				if v {
					res[k] = map[string]any{"CFBundleIdentifier": k}
				}
			}
			h.mu.Unlock()
			_ = sendBigEndianXMLPlist(tlsConn, map[string]any{"LookupResult": res}, 5*time.Second)
		case "Install":
			pkgPath, _ := req["PackagePath"].(string)
			h.mu.Lock()
			stagedBytes, staged := h.files[pkgPath]
			failNow := h.failInstall
			hangCh := h.hangInstallCh
			startedCh := h.installStarted
			if !failNow && hangCh == nil {
				h.installedApps["com.example.TestApp"] = staged
				if staged {
					h.lastInstalled = append([]byte(nil), stagedBytes...)
				}
			}
			h.mu.Unlock()
			if startedCh != nil {
				select {
				case startedCh <- pkgPath:
				default:
				}
			}
			if hangCh != nil {
				<-hangCh
				return
			}
			if failNow {
				_ = sendBigEndianXMLPlist(tlsConn, map[string]any{
					"Error":            "ApplicationVerificationFailed",
					"ErrorDescription": "Failed to verify code signature (FairPlay keybag missing key)",
				}, 5*time.Second)
				return
			}
			if !staged {
				_ = sendBigEndianXMLPlist(tlsConn, map[string]any{
					"Error":            "PackageInspectionFailed",
					"ErrorDescription": "missing staged IPA",
				}, 5*time.Second)
				return
			}
			_ = sendBigEndianXMLPlist(tlsConn, map[string]any{"Status": "VerifyingApplication", "PercentComplete": uint64(60)}, 5*time.Second)
			_ = sendBigEndianXMLPlist(tlsConn, map[string]any{"Status": "Complete", "PercentComplete": uint64(100)}, 5*time.Second)
		}
	}

	dialer := func() (net.Conn, error) {
		clientSide, serverSide := newBufferedConnPair()
		go func(conn net.Conn) {
			req, recvErr := recvUSBMuxPlist(conn)
			if recvErr != nil {
				conn.Close()
				return
			}
			switch req["MessageType"] {
			case "ListDevices":
				_ = sendUSBMuxPlist(conn, 1, map[string]any{
					"DeviceList": []any{
						map[string]any{
							"DeviceID":    uint64(7),
							"MessageType": "Attached",
							"Properties": map[string]any{
								"SerialNumber":   testUDID,
								"ConnectionType": "USB",
							},
						},
					},
				})
				conn.Close()
			case "ReadBUID":
				_ = sendUSBMuxPlist(conn, 1, map[string]any{"BUID": "BUID-5678"})
				conn.Close()
			case "ReadPairRecord":
				_ = sendUSBMuxPlist(conn, 1, map[string]any{
					"PairRecordData": pairBytes,
				})
				conn.Close()
			case "Connect":
				pRaw, _ := toUint32(req["PortNumber"])
				port := uint16(((pRaw & 0xff) << 8) | ((pRaw >> 8) & 0xff))
				_ = sendUSBMuxPlist(conn, 2, map[string]any{"MessageType": "Result", "Number": uint64(0)})
				switch port {
				case lockdownPort:
					serveLockdown(conn)
				case portATC:
					serveATC(conn)
				case portAFC:
					serveAFC(conn)
				case portProxy:
					serveProxy(conn)
				default:
					conn.Close()
				}
			default:
				conn.Close()
			}
		}(serverSide)
		return clientSide, nil
	}

	return h, dialer
}

type handlerRoundTripper struct {
	handler http.HandlerFunc
}

func (rt handlerRoundTripper) RoundTrip(req *http.Request) (*http.Response, error) {
	rec := httptest.NewRecorder()
	rt.handler(rec, req)
	return rec.Result(), nil
}

func TestEndToEndAirFairSyncAndInstall(t *testing.T) {
	harness, dialer := startMockIOSHarness(t)
	prevDial := usbmuxDialFunc
	prevTransport := airFairHTTPTransport
	prevJournal := stagingJournalPath
	stagingJournalPath = filepath.Join(t.TempDir(), "pending-device-staging.json")
	usbmuxDialFunc = dialer
	defer func() {
		usbmuxDialFunc = prevDial
		airFairHTTPTransport = prevTransport
		stagingJournalPath = prevJournal
	}()

	// Mock 3u AirFair cloud server verifying Step 2 + cookie persistence + Step 3
	var sawCookie bool
	var httpCalls int
	var lastHost string
	var onStep2Hook func()
	airFairHTTPTransport = handlerRoundTripper{handler: func(w http.ResponseWriter, r *http.Request) {
		httpCalls++
		lastHost = r.URL.Host
		raw, err := io.ReadAll(r.Body)
		if err != nil {
			t.Errorf("read body: %v", err)
			w.WriteHeader(500)
			return
		}
		kind, _, payload, err := parseAirFairPack(raw)
		if err != nil {
			t.Errorf("parse request pack: %v", err)
			w.WriteHeader(400)
			return
		}
		switch kind {
		case packKindStep2Req:
			if onStep2Hook != nil {
				onStep2Hook()
			}
			udidLen := binary.LittleEndian.Uint32(payload[0:4])
			if udidLen != 24 || string(payload[4:]) != "000081500011223344556677" {
				t.Errorf("unexpected step2 payload: %x", payload)
			}
			http.SetCookie(w, &http.Cookie{Name: "asi", Value: "1", Path: "/"})
			var resp bytes.Buffer
			var hdr [8]byte
			binary.LittleEndian.PutUint32(hdr[0:4], 0x12345678)
			binary.LittleEndian.PutUint32(hdr[4:8], 84)
			resp.Write(hdr[:])
			resp.Write(bytes.Repeat([]byte{0x7E}, 84))
			_, _ = w.Write(makeAirFairPack(resp.Bytes(), packKindStep2Resp))
		case packKindStep3Req:
			if c, cErr := r.Cookie("asi"); cErr == nil && c.Value == "1" {
				sawCookie = true
			}
			// Verify UDID decoded to 12 bytes at offset 12..28
			udidByteLen := binary.LittleEndian.Uint32(payload[12:16])
			wantUDID, _ := hex.DecodeString("000081500011223344556677")
			if udidByteLen != 12 || !bytes.Equal(payload[16:28], wantUDID) {
				t.Errorf("step3 udid bytes mismatch: len=%d", udidByteLen)
			}
			var resp bytes.Buffer
			writeBlob := func(b []byte) {
				var l [4]byte
				binary.LittleEndian.PutUint32(l[:], uint32(len(b)))
				resp.Write(l[:])
				resp.Write(b)
			}
			writeBlob([]byte("MOCK-AFSYNC-RS-PAYLOAD"))
			writeBlob([]byte("MOCK-RS-SIG"))
			writeBlob([]byte("1,2,3,4,5,7,10,14,19,32,36"))
			_, _ = w.Write(makeAirFairPack(resp.Bytes(), packKindStep3Resp))
		default:
			w.WriteHeader(400)
		}
	}}
	cloudURL := "https://a2-s.3u.com?pc_vs=9.01.010"

	// 1. Inspect devices before sync
	muxDevs, err := listMuxDevices()
	if err != nil || len(muxDevs) != 1 {
		t.Fatalf("listMuxDevices: %v, count=%d", err, len(muxDevs))
	}
	before := inspectConnectedDevice(context.Background(), muxDevs[0])
	if !before.Paired || before.AirFairSynced || before.AirFairStatus != "unsynced" || before.Name != "Mock iPhone 17 Pro" {
		t.Fatalf("unexpected device entry before sync: %+v", before)
	}

	// 2. Run combined AirFair sync + IPA install (atomic path replacement mid-sync must still upload original pinned bytes!)
	tmpDir := t.TempDir()
	ipaPath := buildTestC1F2IPA(t, tmpDir)
	originalBytes, err := os.ReadFile(ipaPath)
	if err != nil {
		t.Fatal(err)
	}
	onStep2Hook = func() {
		replacement := filepath.Join(tmpDir, "evil.ipa")
		_ = os.WriteFile(replacement, []byte("REPLACED-ON-DISK-DURING-SYNC"), 0o600)
		_ = os.Rename(replacement, ipaPath)
	}
	ld, err := dialLockdown(muxDevs[0], true)
	if err != nil {
		t.Fatalf("dialLockdown: %v", err)
	}
	defer ld.Close()

	outcome, err := installIPAToDevice(context.Background(), ld, ipaPath, true, false, "3u", cloudURL, func(_, _ string, _, _ int) {})
	onStep2Hook = nil
	if err != nil {
		t.Fatalf("installIPAToDevice: %v", err)
	}
	if !sawCookie {
		t.Fatal("session cookie asi=1 was not preserved from Step 2 to Step 3")
	}
	if !outcome.Success || outcome.Sync == nil || outcome.Sync.AuthNumbers != "1,2,3,4,5,7,10,14,19,32,36" {
		t.Fatalf("unexpected install outcome: %+v", outcome)
	}
	harness.mu.Lock()
	rs := string(harness.files["/AirFair/sync/afsync.rs"])
	sig := string(harness.files["/AirFair/sync/afsync.rs.sig"])
	finished := harness.atcFinished
	installed := harness.installedApps["com.example.TestApp"]
	uploadedCopy := append([]byte(nil), harness.lastInstalled...)
	harness.mu.Unlock()
	if rs != "MOCK-AFSYNC-RS-PAYLOAD" || sig != "MOCK-RS-SIG" || !finished || !installed {
		t.Fatalf("device state mismatch: rs=%q sig=%q finished=%v installed=%v", rs, sig, finished, installed)
	}
	if !bytes.Equal(uploadedCopy, originalBytes) {
		t.Fatalf("uploaded bytes (%d) did not match original pinned IPA (%d)", len(uploadedCopy), len(originalBytes))
	}

	// Restore valid IPA for subsequent subtests
	ipaPath = buildTestC1F2IPA(t, t.TempDir())

	// 3. Re-inspect device: AirFairSynced is now true ("synced"), and withSync=false makes zero HTTP calls
	after := inspectConnectedDevice(context.Background(), muxDevs[0])
	if !after.AirFairSynced || after.AirFairStatus != "synced" || len(after.SyncedProviders) != 1 || after.SyncedProviders[0] != "3u" {
		t.Fatalf("expected AirFairStatus=synced (3u) after sync: %+v", after)
	}
	callsBeforeNoSync := httpCalls
	skipped, err := installIPAToDevice(context.Background(), ld, ipaPath, false, true, "", cloudURL, func(_, _ string, _, _ int) {})
	if err != nil || !skipped.AlreadyInstalled {
		t.Fatalf("expected AlreadyInstalled=true: outcome=%+v err=%v", skipped, err)
	}
	if httpCalls != callsBeforeNoSync {
		t.Fatalf("expected 0 AirFair HTTP calls when withSync=false, got %d", httpCalls-callsBeforeNoSync)
	}

	// 3b. Default i4 provider hits a2-s.i4.cn, rejects mismatched c1f2 IPA when withSync=true, and accumulates both 3u + i4 markers
	a775IPA := buildTestA775IPA(t, t.TempDir())
	if _, err := installIPAToDevice(context.Background(), ld, ipaPath, true, false, "i4", "", func(_, _ string, _, _ int) {}); err == nil || !strings.Contains(err.Error(), "a775") {
		t.Fatalf("expected channel mismatch error when installing c1f2 IPA under i4 sync, got %v", err)
	}
	i4Sync, err := runAirFairSync(context.Background(), ld, "i4", "", func(_, _ string, _, _ int) {})
	if err != nil {
		t.Fatalf("runAirFairSync(context.Background(), i4): %v", err)
	}
	if lastHost != "a2-s.i4.cn" || i4Sync.Provider != "i4" || i4Sync.Selector != "a775eea7:00000005" {
		t.Fatalf("unexpected i4 sync outcome (host=%q): %+v", lastHost, i4Sync)
	}
	bothSynced := inspectConnectedDevice(context.Background(), muxDevs[0])
	if len(bothSynced.SyncedSelectors) != 2 || len(bothSynced.SyncedProviders) != 2 {
		t.Fatalf("expected merged 3u+i4 synced selectors on device, got %+v", bothSynced)
	}
	if _, err := installIPAToDevice(context.Background(), ld, a775IPA, true, true, "", "", func(_, _ string, _, _ int) {}); err != nil {
		t.Fatalf("installIPAToDevice(a775, auto provider): %v", err)
	}

	// If device marker is erased (e.g. device restored), inspectConnectedDevice reports "unsynced"
	harness.mu.Lock()
	delete(harness.files, airFairMarkerPath)
	harness.mu.Unlock()
	resetEntry := inspectConnectedDevice(context.Background(), muxDevs[0])
	if resetEntry.AirFairSynced || resetEntry.AirFairStatus != "unsynced" {
		t.Fatalf("expected unsynced after device marker removal, got %+v", resetEntry)
	}

	// 4. In-place mutation of open IPA during sync must abort before/during upload and leave no staging file
	mutatedIPA := buildTestC1F2IPA(t, t.TempDir())
	onStep2Hook = func() {
		f, openErr := os.OpenFile(mutatedIPA, os.O_WRONLY|os.O_APPEND, 0)
		if openErr == nil {
			_, _ = f.Write([]byte("IN-PLACE-TAIL"))
			_ = f.Close()
		}
	}
	if _, err := installIPAToDevice(context.Background(), ld, mutatedIPA, true, false, "3u", cloudURL, func(_, _ string, _, _ int) {}); err == nil {
		t.Fatal("expected in-place file mutation during sync to abort install")
	}
	onStep2Hook = nil

	// 5. Install failure must clean up /PublicStaging/unfairplay-*.ipa via AFC
	harness.mu.Lock()
	harness.failInstall = true
	for k := range harness.files {
		if strings.HasPrefix(k, "/PublicStaging/") {
			delete(harness.files, k)
		}
	}
	harness.mu.Unlock()

	if _, err := installIPAToDevice(context.Background(), ld, ipaPath, false, false, "", cloudURL, func(_, _ string, _, _ int) {}); err == nil {
		t.Fatal("expected install failure when failInstall=true")
	}
	harness.mu.Lock()
	harness.failInstall = false
	for k := range harness.files {
		if strings.HasPrefix(k, "/PublicStaging/") {
			harness.mu.Unlock()
			t.Fatalf("orphaned staging file remained on device after install failure: %s", k)
		}
	}
	harness.mu.Unlock()

	// 6. Cancellation mid-install unblocks immediately and cleans up /PublicStaging/unfairplay-*.ipa;
	// if cleanup fails while disconnected, reconnect sweep deletes the recorded staging file!
	hangCh := make(chan struct{})
	startedCh := make(chan string, 1)
	installCtx, cancelInstall := context.WithCancel(context.Background())
	harness.mu.Lock()
	harness.hangInstallCh = hangCh
	harness.installStarted = startedCh
	harness.mu.Unlock()

	errCh := make(chan error, 1)
	go func() {
		_, cErr := installIPAToDevice(installCtx, ld, ipaPath, false, false, "", cloudURL, func(_, _ string, _, _ int) {})
		errCh <- cErr
	}()
	stagedPath := <-startedCh
	_ = inspectConnectedDevice(context.Background(), muxDevs[0])
	harness.mu.Lock()
	_, activeAfterScan := harness.files[stagedPath]
	harness.mu.Unlock()
	if !activeAfterScan {
		t.Error("device refresh deleted active staging file")
	}
	cancelInstall()
	cancelErr := <-errCh
	close(hangCh)
	if !errors.Is(cancelErr, errOperationCancelled) {
		t.Fatalf("expected errOperationCancelled, got %v", cancelErr)
	}
	harness.mu.Lock()
	_, stillThere := harness.files[stagedPath]
	harness.hangInstallCh = nil
	harness.installStarted = nil
	harness.mu.Unlock()
	if stillThere {
		t.Fatalf("staging file %s was not cleaned up on cancellation", stagedPath)
	}

	// Simulate failed cleanup during disconnect, followed by automatic sweep on next list
	hangCh2 := make(chan struct{})
	startedCh2 := make(chan string, 1)
	installCtx2, cancelInstall2 := context.WithCancel(context.Background())
	harness.mu.Lock()
	harness.hangInstallCh = hangCh2
	harness.installStarted = startedCh2
	harness.rejectAFCRemove = true
	harness.mu.Unlock()

	errCh2 := make(chan error, 1)
	go func() {
		_, cErr := installIPAToDevice(installCtx2, ld, ipaPath, false, false, "", cloudURL, func(_, _ string, _, _ int) {})
		errCh2 <- cErr
	}()
	stagedPath2 := <-startedCh2
	cancelInstall2()
	cancelErr2 := <-errCh2
	close(hangCh2)
	if cancelErr2 == nil || !strings.Contains(cancelErr2.Error(), "下次连接") {
		t.Fatalf("expected deferred cleanup notice, got %v", cancelErr2)
	}
	harness.mu.Lock()
	_, existsBeforeSweep := harness.files[stagedPath2]
	harness.rejectAFCRemove = false
	harness.hangInstallCh = nil
	harness.installStarted = nil
	harness.mu.Unlock()
	if !existsBeforeSweep {
		t.Fatalf("expected %s to remain while rejectAFCRemove=true", stagedPath2)
	}

	// Reconnect (`inspectConnectedDevice`) must sweep and delete stagedPath2
	_ = inspectConnectedDevice(context.Background(), muxDevs[0])
	harness.mu.Lock()
	_, existsAfterSweep := harness.files[stagedPath2]
	harness.mu.Unlock()
	if existsAfterSweep {
		t.Fatalf("expected reconnect sweep to delete %s", stagedPath2)
	}
}
