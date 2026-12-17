// extra_coverage_test.go — additional tests to push coverage over 80%.
package main

import (
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// ─────────────────────────────────────────────────────────────────────────────
// serveWebRTC — WebSocket upgrade path (MSE /api/ws)
// ─────────────────────────────────────────────────────────────────────────────

func TestServeWebRTC_WSUpgrade(t *testing.T) {
	// Fake go2rtc raw TCP listener: reads the HTTP upgrade, replies with 101.
	wsListener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer wsListener.Close()
	wsAddr := wsListener.Addr().(*net.TCPAddr)

	go func() {
		conn, err := wsListener.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		buf := make([]byte, 4096)
		conn.Read(buf)                                                                                                //nolint:errcheck
		io.WriteString(conn, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n") //nolint:errcheck
		io.Copy(io.Discard, conn)                                                                                     //nolint:errcheck
	}()

	cfg := newTestConfig(t, "", fmt.Sprintf("%s:%d", wsAddr.IP, wsAddr.Port))
	cfg.go2rtcHost = wsAddr.IP.String()
	cfg.webrtcWSPort = wsAddr.Port
	p := newProxy(cfg)

	// We need a real httptest.Server so Hijacker is available.
	srv := httptest.NewServer(http.HandlerFunc(p.serveWebRTC))
	defer srv.Close()

	proxyAddr := strings.TrimPrefix(srv.URL, "http://")
	conn, err := net.DialTimeout("tcp", proxyAddr, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()

	wsKey := "dGhlIHNhbXBsZSBub25jZQ=="
	httpReq := "GET /webrtc/api/ws?src=camera HTTP/1.1\r\n" +
		"Host: " + proxyAddr + "\r\n" +
		"Upgrade: websocket\r\n" +
		"Connection: Upgrade\r\n" +
		"Sec-WebSocket-Key: " + wsKey + "\r\n" +
		"Sec-WebSocket-Version: 13\r\n\r\n"
	conn.Write([]byte(httpReq)) //nolint:errcheck

	conn.SetReadDeadline(time.Now().Add(3 * time.Second))
	buf := make([]byte, 512)
	n, _ := conn.Read(buf)
	if !strings.Contains(string(buf[:n]), "101") {
		t.Errorf("expected 101 from WebRTC WS tunnel, got: %q", string(buf[:n]))
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// serveDetector — WebSocket upgrade path (/detector/detections)
// ─────────────────────────────────────────────────────────────────────────────

func TestServeDetector_WSUpgrade(t *testing.T) {
	wsListener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer wsListener.Close()
	wsAddr := wsListener.Addr().(*net.TCPAddr)

	go func() {
		conn, err := wsListener.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		buf := make([]byte, 4096)
		conn.Read(buf)                                                                                                //nolint:errcheck
		io.WriteString(conn, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n") //nolint:errcheck
		io.Copy(io.Discard, conn)                                                                                     //nolint:errcheck
	}()

	cfg := newTestConfig(t, fmt.Sprintf("%s:%d", wsAddr.IP, wsAddr.Port), "")
	cfg.detectorHost = wsAddr.IP.String()
	cfg.detectorWSPort = wsAddr.Port
	p := newProxy(cfg)

	srv := httptest.NewServer(http.HandlerFunc(p.serveDetector))
	defer srv.Close()

	proxyAddr := strings.TrimPrefix(srv.URL, "http://")
	conn, err := net.DialTimeout("tcp", proxyAddr, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()

	wsKey := "dGhlIHNhbXBsZSBub25jZQ=="
	httpReq := "GET /detector/detections HTTP/1.1\r\n" +
		"Host: " + proxyAddr + "\r\n" +
		"Upgrade: websocket\r\n" +
		"Connection: Upgrade\r\n" +
		"Sec-WebSocket-Key: " + wsKey + "\r\n" +
		"Sec-WebSocket-Version: 13\r\n\r\n"
	conn.Write([]byte(httpReq)) //nolint:errcheck

	conn.SetReadDeadline(time.Now().Add(3 * time.Second))
	buf := make([]byte, 512)
	n, _ := conn.Read(buf)
	if !strings.Contains(string(buf[:n]), "101") {
		t.Errorf("expected 101 from detector WS tunnel, got: %q", string(buf[:n]))
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// truncate helper
// ─────────────────────────────────────────────────────────────────────────────

func TestTruncate(t *testing.T) {
	cases := []struct {
		input string
		max   int
		want  string
	}{
		{"hello", 10, "hello"},
		{"hello world", 5, "hello"},
		{"  spaces  ", 20, "spaces"},
		{"", 10, ""},
	}
	for _, tc := range cases {
		got := truncate(tc.input, tc.max)
		if got != tc.want {
			t.Errorf("truncate(%q, %d) = %q, want %q", tc.input, tc.max, got, tc.want)
		}
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// tunnelWebSocket — upstream rejects upgrade (non-101)
// ─────────────────────────────────────────────────────────────────────────────

func TestTunnelWebSocket_UpstreamRejectsUpgrade(t *testing.T) {
	// Fake upstream that responds with 400 to the WS handshake.
	badUpstream, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer badUpstream.Close()

	upAddr := badUpstream.Addr().(*net.TCPAddr)
	go func() {
		conn, err := badUpstream.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		// Drain request and send a non-101.
		buf := make([]byte, 1024)
		conn.Read(buf)                                                                //nolint:errcheck
		io.WriteString(conn, "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n") //nolint:errcheck
	}()

	proxySrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		tunnelWebSocket(w, r, upAddr.IP.String(), upAddr.Port, "/"+strings.TrimPrefix(r.URL.Path, "/ws/"), "")
	}))
	defer proxySrv.Close()

	proxyAddr := strings.TrimPrefix(proxySrv.URL, "http://")
	conn, err := net.DialTimeout("tcp", proxyAddr, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()

	req := "GET /ws/test HTTP/1.1\r\n" +
		"Host: " + proxyAddr + "\r\n" +
		"Upgrade: websocket\r\n" +
		"Connection: Upgrade\r\n" +
		"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" +
		"Sec-WebSocket-Version: 13\r\n\r\n"
	conn.Write([]byte(req)) //nolint:errcheck

	conn.SetReadDeadline(time.Now().Add(3 * time.Second))
	buf := make([]byte, 512)
	n, _ := conn.Read(buf)
	// Proxy should return 502.
	if !strings.Contains(string(buf[:n]), "502") {
		t.Errorf("expected 502, got: %q", string(buf[:n]))
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// writeSpecAtomic — existing file gets backed up
// ─────────────────────────────────────────────────────────────────────────────

func TestWriteSpecAtomic_BackupCreated(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "spec.json")
	original := []byte(`{"version":1}`)
	if err := os.WriteFile(path, original, 0o644); err != nil {
		t.Fatal(err)
	}

	spec := map[string]interface{}{"version": 2, "frame_size": []interface{}{1920.0, 1080.0}}
	if err := writeSpecAtomic(path, spec); err != nil {
		t.Fatal(err)
	}

	// Backup must exist.
	bakPath := path + ".bak"
	if _, err := os.Stat(bakPath); err != nil {
		t.Errorf("backup file not created: %v", err)
	}
	// Backup must contain the original content.
	bak, err := os.ReadFile(bakPath)
	if err != nil {
		t.Fatal(err)
	}
	if string(bak) != string(original) {
		t.Errorf("backup content wrong: got %q, want %q", bak, original)
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// serveStatic — MIME type is set for .json extension
// ─────────────────────────────────────────────────────────────────────────────

func TestServeStatic_JSONMime(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	// Write a JSON file in staticRoot.
	jsonFile := filepath.Join(cfg.staticRoot, "data.json")
	if err := os.WriteFile(jsonFile, []byte(`{"ok":true}`), 0o644); err != nil {
		t.Fatal(err)
	}

	p := newProxy(cfg)
	srv := httptest.NewServer(http.HandlerFunc(p.serveStatic))
	defer srv.Close()

	resp, err := http.Get(srv.URL + "/data.json")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200, got %d", resp.StatusCode)
	}
	ct := resp.Header.Get("Content-Type")
	if !strings.HasPrefix(ct, "application/json") {
		t.Errorf("expected application/json, got %q", ct)
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// proxySimple — PUT body forwarded correctly
// ─────────────────────────────────────────────────────────────────────────────

func TestProxySimple_PUTBodyForwarded(t *testing.T) {
	var receivedBody []byte
	upstream := startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPut {
			t.Errorf("expected PUT, got %s", r.Method)
		}
		receivedBody, _ = io.ReadAll(r.Body)
		w.WriteHeader(http.StatusOK)
	})

	cfg := newTestConfig(t, hostPort(upstream), "")
	p := newProxy(cfg)

	body := []byte(`{"test":"body"}`)
	req := httptest.NewRequest(http.MethodPut, "/proxy-put", strings.NewReader(string(body)))
	req.ContentLength = int64(len(body))
	req.Header.Set("Content-Type", "application/json")
	w := httptest.NewRecorder()
	p.proxySimple(w, req, cfg.detectorBase+"/example")

	if w.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d", w.Code)
	}
	if string(receivedBody) != string(body) {
		t.Errorf("body not forwarded: got %q, want %q", receivedBody, body)
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// forwardStream — upstream non-200 status is forwarded
// ─────────────────────────────────────────────────────────────────────────────

func TestForwardStream_UpstreamError(t *testing.T) {
	sseConsumerCount.Store(0)
	upstream := startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusServiceUnavailable)
	})

	p := newProxy(newTestConfig(t, "", ""))
	proxySrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		p.forwardStream(w, r, upstream.URL+"/stream", 5)
	}))
	defer proxySrv.Close()

	resp, err := http.Get(proxySrv.URL + "/stream")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("expected 503 from upstream forwarded, got %d", resp.StatusCode)
	}
}
