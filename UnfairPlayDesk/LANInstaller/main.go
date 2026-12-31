package main

import (
	"crypto/hmac"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"html"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"syscall"
	"time"
)

type share struct {
	invalid      atomic.Bool
	watch        *fileWatch
	delivery     delivery
	file         *os.File
	info         os.FileInfo
	network      *net.IPNet
	host, prefix string
	app          *metadata
	assetKey     []byte
	events       *session
}

func stamp(info os.FileInfo) string {
	s := info.Sys().(*syscall.Stat_t)
	return fmt.Sprintf("%d:%d:%d:%d:%d:%d", s.Dev, s.Ino, s.Size, s.Mode, info.ModTime().Unix(), info.ModTime().Nanosecond())
}
func fullStamp(info os.FileInfo) string {
	ctime := info.Sys().(*syscall.Stat_t).Ctimespec
	return fmt.Sprintf("%s:%d:%d", stamp(info), ctime.Sec, ctime.Nsec)
}

func subnet(ip net.IP) *net.IPNet {
	if ip.To4() == nil || !(ip.IsPrivate() || ip.IsLinkLocalUnicast()) {
		return nil
	}
	interfaces, _ := net.Interfaces()
	for _, iface := range interfaces {
		if iface.Flags&net.FlagUp == 0 || !(strings.HasPrefix(iface.Name, "en") || strings.HasPrefix(iface.Name, "bridge")) {
			continue
		}
		addrs, _ := iface.Addrs()
		for _, a := range addrs {
			if n, ok := a.(*net.IPNet); ok && n.IP.Equal(ip) {
				return n
			}
		}
	}
	return nil
}
func run() error {
	addr := flag.String("ip", "", "LAN IPv4")
	path := flag.String("file", "", "IPA")
	expected := flag.String("stamp", "", "original stamp")
	consent := flag.String("account-consent", "", "file stamp confirmed for sharing account metadata")
	flag.Parse()
	ip := net.ParseIP(*addr)
	network := subnet(ip)
	if network == nil {
		return errors.New("请选择已连接的 Wi-Fi 或以太网地址。")
	}
	return startShare(ip, network, *path, *expected, *consent, os.Stdout, net.Listen)
}

func startShare(ip net.IP, network *net.IPNet, path, expected, consent string, out io.Writer, listen func(string, string) (net.Listener, error)) error {
	if !strings.EqualFold(filepath.Ext(path), ".ipa") {
		return errors.New("只能选择 IPA 文件。")
	}
	fd, err := syscall.Open(path, syscall.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return errors.New("无法打开 IPA，请重新选择文件。")
	}
	f := os.NewFile(uintptr(fd), path)
	defer f.Close()
	watch := monitor(f)
	if watch != nil {
		defer syscall.Close(watch.queue)
	}
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() == 0 || fullStamp(info) != expected {
		return errors.New("文件已变化或为空，请重新选择。")
	}
	meta, err := inspectPackage(f, info.Size())
	if err != nil {
		return err
	}
	if notice := accountNotice(f, info.Size()); notice != "" && consent != fullStamp(info) {
		// No token, listening socket, or QR link until this exact file is confirmed.
		return json.NewEncoder(out).Encode(map[string]string{"privacy": notice})
	}
	token := make([]byte, 24)
	if _, err = rand.Read(token); err != nil {
		return errors.New("无法生成安装链接。")
	}
	listener, err := listen("tcp4", ip.String()+":0")
	if err != nil {
		return errors.New("无法启动服务，请检查局域网权限和所选地址。")
	}
	defer listener.Close()
	s := &share{
		watch: watch, file: f, info: info, network: network, host: listener.Addr().String(),
		prefix: "/" + hex.EncodeToString(token) + "/", app: meta, assetKey: make([]byte, 32),
	}
	if !s.validFile() {
		return errors.New("读取期间 IPA 已变化，请重新选择。")
	}
	if _, err = rand.Read(s.assetKey); err != nil {
		return errors.New("无法生成临时安装地址。")
	}
	server := &http.Server{Handler: s, WriteTimeout: 15 * time.Minute, ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 10 * time.Second, IdleTimeout: 20 * time.Second, MaxHeaderBytes: 16384, ErrorLog: log.New(io.Discard, "", 0)}
	const ttl = 15 * time.Minute
	s.events = &session{Link: "http://" + s.host + s.prefix, Expires: time.Now().Add(ttl).Unix()}
	if err = s.events.advance("", waiting); err != nil {
		return err
	}
	return s.serve(server, listener)
}

// Revoke an idle QR code even when no further requests arrive. Comparing
// wall time on each tick also catches deadlines passed while the Mac slept.
func (s *share) serve(server *http.Server, listener net.Listener) error {
	done := make(chan error, 1)
	go func() { done <- server.Serve(listener) }()
	poll := time.NewTicker(250 * time.Millisecond)
	defer poll.Stop()
	defer server.Close()
	for {
		select {
		case err := <-done:
			if err != http.ErrServerClosed {
				return errors.New("网络服务已中断，请重新开启。")
			}
			return nil
		case <-poll.C:
			if s.expired() || !s.validFile() {
				return nil
			}
		}
	}
}

func (s *share) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	h := w.Header()
	h.Set("Cache-Control", "no-store")
	h.Set("Referrer-Policy", "no-referrer")
	h.Set("X-Content-Type-Options", "nosniff")
	h.Set("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'")
	if s.expired() {
		http.Error(w, "安装链接已到期。", http.StatusGone)
		return
	}
	client, _, _ := net.SplitHostPort(r.RemoteAddr)
	if !s.network.Contains(net.ParseIP(client)) || !strings.EqualFold(r.Host, s.host) {
		http.NotFound(w, r)
		return
	}
	// Only the QR landing page and this client's install asset are served.
	landing := hmac.Equal([]byte(r.URL.Path), []byte(s.prefix))
	if !landing && !hmac.Equal([]byte(r.URL.Path), []byte(s.packagePath(client))) {
		http.NotFound(w, r)
		return
	}
	if r.Method != "GET" && r.Method != "HEAD" {
		h.Set("Allow", "GET, HEAD")
		http.Error(w, "Method not allowed", 405)
		return
	}
	if !s.validFile() {
		http.Error(w, "文件已变化，请在 Mac 上重新生成安装二维码。", 410)
		return
	}
	if landing {
		h.Set("Content-Type", "text/html; charset=utf-8")
		if r.Method == http.MethodGet {
			s.events.advance(client, openedPage)
		}
		fmt.Fprintf(w, page, html.EscapeString(s.app.Title), html.EscapeString(s.app.Version),
			float64(s.info.Size())/(1<<20), url.QueryEscape(s.publicManifest(client)))
		return
	}
	h.Set("Content-Type", "application/octet-stream")
	counter := &transfer{ResponseWriter: w, client: client, events: s.events, send: r.Method == http.MethodGet}
	http.ServeContent(counter, r, "install.ipa", s.info.ModTime(), io.NewSectionReader(s, 0, s.info.Size()))
	if s.delivery.complete(client, counter, s.info.Size()) && s.validFile() && !s.expired() {
		s.events.advance(client, sentFile)
	}
}

type transfer struct {
	client string
	failed bool
	http.ResponseWriter
	events *session
	send   bool
	status int
	count  int64
}

func (t *transfer) WriteHeader(status int) {
	t.status = status
	if t.send && (status == 200 || status == 206) {
		t.events.advance(t.client, requestedFile)
	}
	t.ResponseWriter.WriteHeader(status)
}
func (t *transfer) Write(b []byte) (int, error) {
	n, err := t.ResponseWriter.Write(b)
	t.count += int64(n)
	if err != nil || n != len(b) {
		t.failed = true
	}
	return n, err
}

const page = `<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>一键安装 · UnfairPlay</title>
<style>
:root{color-scheme:light dark;--bg:#f3f5fb;--card:white;--ink:#17213d;--sub:#526077;--blue:#2756bf}
@media(prefers-color-scheme:dark){:root{--bg:#11141c;--card:#1e2330;--ink:#f5f7ff;--sub:#b5bfd8;--blue:#93b7ff}}
body{margin:0;background:var(--bg);color:var(--ink);font:16px -apple-system,sans-serif}
main{margin:9vh auto;padding:24px;max-width:400px}section{background:var(--card);border-radius:24px;padding:24px;box-shadow:0 8px 32px #1428570c}
b{color:var(--blue);font-size:14px}h1{font-size:24px;margin:26px 0 6px}
h1,p{overflow-wrap:anywhere}p{color:var(--sub);font-size:14px;line-height:1.6}
a{display:block;margin-top:20px;padding:15px;border-radius:14px;background:#165aca;color:white;text-align:center;font-weight:600;text-decoration:none}
</style></head><body><main><section>
<b>UnfairPlay · 一键安装</b><h1>%s</h1><p>构建版本 %s · %.1f MiB</p>
<p>点击安装后，api.palera.in 会接收应用名称、标识符、版本和临时局域网地址，生成安装清单。IPA 由 Mac 通过 HTTP 提供。</p>
<a href="itms-services://?action=download-manifest&amp;url=%s">安装到 iPhone</a>
</section><p>请保持 Mac 安装窗口开启。仅安装你有权使用的应用，并在系统提示中核对应用名称。</p></main></body></html>`

func main() {
	if err := run(); err != nil {
		json.NewEncoder(os.Stdout).Encode(map[string]string{"failure": err.Error()})
		os.Exit(1)
	}
}
