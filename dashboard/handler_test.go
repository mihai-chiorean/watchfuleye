package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha1"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// ─────────────────────────────────────────────────────────────────────────────
// Helpers
// ─────────────────────────────────────────────────────────────────────────────

type successfulZoneUpdater struct{}

func (successfulZoneUpdater) Current(_ context.Context, _ config) ([]byte, zoneAck, error) {
	body := []byte(validTestZoneSpec)
	ack, err := zoneAckForBytes(body)
	return body, ack, err
}

func (successfulZoneUpdater) Update(_ context.Context, _ config, _ []byte, _, expected zoneAck) deviceUpdateResult {
	return deviceUpdateResult{
		PersistentFile: true,
		Expected:       expected,
		Consumers: []consumerUpdate{
			{Name: "detector", Loaded: true, Ack: expected},
			{Name: "notifier", Loaded: true, Ack: expected},
		},
	}
}

type partialZoneUpdater struct{}

func (partialZoneUpdater) Current(ctx context.Context, cfg config) ([]byte, zoneAck, error) {
	return successfulZoneUpdater{}.Current(ctx, cfg)
}

func (partialZoneUpdater) Update(_ context.Context, _ config, _ []byte, _, expected zoneAck) deviceUpdateResult {
	return deviceUpdateResult{
		PersistentFile: true, Expected: expected,
		Consumers: []consumerUpdate{
			{Name: "detector", Loaded: true, Ack: expected},
			{Name: "notifier", Error: "reload unavailable"},
		},
	}
}

func (partialZoneUpdater) Status(_ context.Context, _ config, expected zoneAck) deviceUpdateResult {
	return partialZoneUpdater{}.Update(context.Background(), config{}, nil, zoneAck{}, expected)
}

func (successfulZoneUpdater) Status(_ context.Context, _ config, expected zoneAck) deviceUpdateResult {
	return successfulZoneUpdater{}.Update(context.Background(), config{}, nil, zoneAck{}, expected)
}

type memoryZoneUpdater struct {
	mu     sync.Mutex
	body   []byte
	ack    zoneAck
	backup []byte
}

func newMemoryZoneUpdater(t *testing.T, body []byte) *memoryZoneUpdater {
	t.Helper()
	ack, err := zoneAckForBytes(body)
	if err != nil {
		t.Fatal(err)
	}
	return &memoryZoneUpdater{body: append([]byte(nil), body...), ack: ack}
}

func (u *memoryZoneUpdater) Current(_ context.Context, _ config) ([]byte, zoneAck, error) {
	u.mu.Lock()
	defer u.mu.Unlock()
	return append([]byte(nil), u.body...), u.ack, nil
}

func (u *memoryZoneUpdater) Update(_ context.Context, _ config, body []byte, base, expected zoneAck) deviceUpdateResult {
	u.mu.Lock()
	defer u.mu.Unlock()
	if base != u.ack {
		return deviceUpdateResult{Conflict: true, Expected: expected, Error: errPersistentZoneConflict.Error()}
	}
	u.backup = append([]byte(nil), u.body...)
	u.body = append([]byte(nil), body...)
	u.ack = expected
	return deviceUpdateResult{
		PersistentFile: true,
		Expected:       expected,
		Consumers: []consumerUpdate{
			{Name: "detector", Loaded: true, Ack: expected},
			{Name: "notifier", Loaded: true, Ack: expected},
		},
	}
}

func (u *memoryZoneUpdater) Status(_ context.Context, _ config, expected zoneAck) deviceUpdateResult {
	_, actual, _ := u.Current(context.Background(), config{})
	return deviceUpdateResult{PersistentFile: actual == expected, Expected: expected}
}

const validTestZoneSpec = `{
  "schema":"swift-edge-vision.zone-spec/v1","revision":1,"version":1,"camera_id":"test-camera",
  "frame_size":[1920,1080],
  "calibration":{"reference_captured_at":"2026-01-31T00:00:00Z","reference_image_sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","tap_size":[320,180],"min_confident_landmarks":3,"small_translation_max_px":6,"large_translation_px":25,"sustain_samples":3,"max_rotation_degrees":0.35,"max_scale_delta":0.005},
  "calibration_landmarks":[
    {"name":"a","px":[100,100],"template_size":[3,3],"template_anchor":[1,1],"template_gray_b64":"AAECAwQFBgcI","template_sha256":"f8348e0b1df00833cbbbd08f07abdecc10c0efb78829d7828c62a7f36d0cc549","ncc_min":0.5,"search_radius_px":84},
    {"name":"b","px":[900,200],"template_size":[3,3],"template_anchor":[1,1],"template_gray_b64":"AAECAwQFBgcI","template_sha256":"f8348e0b1df00833cbbbd08f07abdecc10c0efb78829d7828c62a7f36d0cc549","ncc_min":0.5,"search_radius_px":84},
    {"name":"c","px":[1400,500],"template_size":[3,3],"template_anchor":[1,1],"template_gray_b64":"AAECAwQFBgcI","template_sha256":"f8348e0b1df00833cbbbd08f07abdecc10c0efb78829d7828c62a7f36d0cc549","ncc_min":0.5,"search_radius_px":84}
  ],
  "zones":{"motorcycle_zone":{"polygon":[[0,0],[100,0],[100,100]]},"motorcycle_buffer_zone":{"polygon":[[0,0],[200,0],[200,200]]}}
}`

// newTestConfig returns a config pointing all upstreams at the given addresses.
// Passing an empty string uses a dummy address that will fail fast.
func newTestConfig(t *testing.T, detectorAddr, webrtcAddr string) config {
	t.Helper()
	staticRoot := t.TempDir()

	// Create monitor.html for static serving tests.
	if err := os.WriteFile(filepath.Join(staticRoot, "monitor.html"), []byte("<html>test</html>"), 0o644); err != nil {
		t.Fatal(err)
	}
	// The shared zone file the detector and notifier would load.
	zoneSpec := filepath.Join(t.TempDir(), "scene", "zones.json")
	if err := os.MkdirAll(filepath.Dir(zoneSpec), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(zoneSpec, []byte(validTestZoneSpec), 0o644); err != nil {
		t.Fatal(err)
	}

	placeholder := func(addr, def string) string {
		if addr != "" {
			return addr
		}
		return def
	}

	dAddr := placeholder(detectorAddr, "127.0.0.1:19901")
	wAddr := placeholder(webrtcAddr, "127.0.0.1:19903")

	dHost, dPort := splitBaseURL("http://"+dAddr, 9090)
	wHost, wPort := splitBaseURL("http://"+wAddr, 1984)

	return config{
		port:              8080,
		staticRoot:        staticRoot,
		stateDir:          t.TempDir(),
		zoneSpecPath:      zoneSpec,
		listenAddr:        "127.0.0.1",
		authMode:          authModeNone,
		notifierEventsURL: "http://" + dAddr + "/api/events/stream",
		detectorBase:      "http://" + dAddr,
		detectorHost:      dHost,
		detectorWSPort:    dPort,
		webrtcBase:        "http://" + wAddr,
		go2rtcHost:        wHost,
		webrtcWSPort:      wPort,
		maxSSEConsumers:   5,
	}
}

// startFakeServer starts a test HTTP server with the given handler.
func startFakeServer(t *testing.T, h http.HandlerFunc) *httptest.Server {
	t.Helper()
	srv := httptest.NewServer(h)
	t.Cleanup(srv.Close)
	return srv
}

// hostPort extracts "host:port" from a httptest.Server URL.
func hostPort(srv *httptest.Server) string {
	return strings.TrimPrefix(srv.URL, "http://")
}

// ─────────────────────────────────────────────────────────────────────────────
// Static file tests
// ─────────────────────────────────────────────────────────────────────────────

func TestServeStatic_Root(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	p := newProxy(cfg)
	srv := httptest.NewServer(http.HandlerFunc(p.serveStatic))
	defer srv.Close()

	resp, err := http.Get(srv.URL + "/")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200, got %d", resp.StatusCode)
	}
	body, _ := io.ReadAll(resp.Body)
	if !strings.Contains(string(body), "<html>") {
		t.Errorf("expected HTML body, got %q", string(body))
	}
}

func TestServeStatic_TraversalBlocked(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	p := newProxy(cfg)
	srv := httptest.NewServer(http.HandlerFunc(p.serveStatic))
	defer srv.Close()

	resp, err := http.Get(srv.URL + "/../../../etc/passwd")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	// Must not return 200 (either 403 or 404 is fine).
	if resp.StatusCode == http.StatusOK {
		t.Error("path traversal should not return 200")
	}
}

func TestServeStatic_NotFound(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	p := newProxy(cfg)
	srv := httptest.NewServer(http.HandlerFunc(p.serveStatic))
	defer srv.Close()

	resp, err := http.Get(srv.URL + "/nonexistent.html")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("expected 404, got %d", resp.StatusCode)
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// SSE flush latency test — proves events are not buffered at 64 KiB
// ─────────────────────────────────────────────────────────────────────────────

func TestSSEFlushLatency(t *testing.T) {
	// Reset global consumer counter for test isolation.
	sseConsumerCount.Store(0)

	// Upstream SSE server: sends one event then blocks.
	eventSent := make(chan struct{}, 1)
	upstream := startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		w.Header().Set("Cache-Control", "no-cache")
		flusher, ok := w.(http.Flusher)
		if !ok {
			t.Error("upstream: http.Flusher not supported")
			return
		}
		fmt.Fprint(w, "data: {\"frameNum\":1}\n\n")
		flusher.Flush()
		eventSent <- struct{}{}
		<-r.Context().Done() // keep connection open
	})

	cfg := newTestConfig(t, hostPort(upstream), "")
	p := newProxy(cfg)

	proxySrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		p.forwardStream(w, r, cfg.detectorBase+"/api/detections/stream", 5)
	}))
	defer proxySrv.Close()

	// Wait for upstream to signal it sent the event, then measure client receipt.
	select {
	case <-eventSent:
		// upstream signalled after first request connected
	case <-time.After(100 * time.Millisecond):
		// no request yet — that's fine, measure below
	}

	// Connect as SSE client.
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, proxySrv.URL+"/api/detections/stream", nil)
	start := time.Now()
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()

	// Wait for upstream to have sent the event (may have already happened).
	select {
	case <-eventSent:
	case <-time.After(2 * time.Second):
		t.Fatal("upstream did not send event within 2s")
	}

	// Read lines until we get a "data:" line.
	linesCh := make(chan string, 1)
	go func() {
		scanner := bufio.NewScanner(resp.Body)
		for scanner.Scan() {
			line := scanner.Text()
			if strings.HasPrefix(line, "data:") {
				linesCh <- line
				return
			}
		}
		linesCh <- ""
	}()

	select {
	case line := <-linesCh:
		elapsed := time.Since(start)
		if !strings.Contains(line, "frameNum") {
			t.Errorf("unexpected SSE line: %q", line)
		}
		// Critical: must arrive well under the 64 KiB accumulation time.
		// At ~10 KB/s that would be ~6.5 s. We assert < 2 s.
		if elapsed > 2*time.Second {
			t.Errorf("SSE latency too high: %v (buffering regression?)", elapsed)
		}
		t.Logf("SSE event received after %v", elapsed)
	case <-time.After(4 * time.Second):
		t.Error("SSE event did not arrive within 4s — possible buffering regression")
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// SSE consumer limit test
// ─────────────────────────────────────────────────────────────────────────────

func TestSSEConsumerLimit(t *testing.T) {
	sseConsumerCount.Store(0)

	upstream := startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		if f, ok := w.(http.Flusher); ok {
			f.Flush()
		}
		<-r.Context().Done()
	})

	cfg := newTestConfig(t, hostPort(upstream), "")
	cfg.maxSSEConsumers = 2
	p := newProxy(cfg)

	proxySrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		p.forwardStream(w, r, cfg.detectorBase+"/stream", cfg.maxSSEConsumers)
	}))
	defer proxySrv.Close()

	var wg sync.WaitGroup
	var got503 atomic.Bool
	var connected atomic.Int32

	for i := 0; i < 3; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			defer cancel()
			req, _ := http.NewRequestWithContext(ctx, http.MethodGet, proxySrv.URL+"/stream", nil)
			resp, err := http.DefaultClient.Do(req)
			if err != nil {
				return
			}
			defer resp.Body.Close()
			if resp.StatusCode == http.StatusServiceUnavailable {
				got503.Store(true)
			} else {
				connected.Add(1)
				io.Copy(io.Discard, resp.Body) //nolint:errcheck
			}
		}()
	}

	wg.Wait()
	if !got503.Load() {
		t.Error("expected at least one 503 when consumer limit exceeded")
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// WebSocket tunnel test
// ─────────────────────────────────────────────────────────────────────────────

// wsAcceptKey computes the Sec-WebSocket-Accept value per RFC 6455.
func wsAcceptKey(clientKey string) string {
	const guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
	h := sha1.New()
	h.Write([]byte(clientKey + guid))
	return base64.StdEncoding.EncodeToString(h.Sum(nil))
}

func TestWebSocketTunnel_Echo(t *testing.T) {
	// Minimal raw WS server: accepts upgrade, echoes frames byte-for-byte.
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
		br := bufio.NewReader(conn)

		// Read HTTP upgrade request.
		var wsKey string
		for {
			line, err := br.ReadString('\n')
			if err != nil {
				return
			}
			if strings.HasPrefix(line, "Sec-WebSocket-Key:") {
				wsKey = strings.TrimSpace(strings.SplitN(line, ":", 2)[1])
			}
			if line == "\r\n" {
				break
			}
		}

		// Send 101.
		accept := wsAcceptKey(wsKey)
		reply := "HTTP/1.1 101 Switching Protocols\r\n" +
			"Upgrade: websocket\r\n" +
			"Connection: Upgrade\r\n" +
			"Sec-WebSocket-Accept: " + accept + "\r\n\r\n"
		conn.Write([]byte(reply)) //nolint:errcheck

		// Echo loop.
		io.Copy(conn, br) //nolint:errcheck
	}()

	// Proxy.
	proxySrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		tunnelWebSocket(w, r, wsAddr.IP.String(), wsAddr.Port, "/"+strings.TrimPrefix(r.URL.Path, "/ws/"), "")
	}))
	defer proxySrv.Close()

	// Raw TCP client acting as a WS client.
	proxyAddr := strings.TrimPrefix(proxySrv.URL, "http://")
	clientConn, err := net.DialTimeout("tcp", proxyAddr, 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer clientConn.Close()

	wsKey := "dGhlIHNhbXBsZSBub25jZQ=="
	upgradeReq := "GET /ws/echo HTTP/1.1\r\n" +
		"Host: " + proxyAddr + "\r\n" +
		"Upgrade: websocket\r\n" +
		"Connection: Upgrade\r\n" +
		"Sec-WebSocket-Key: " + wsKey + "\r\n" +
		"Sec-WebSocket-Version: 13\r\n\r\n"
	if _, err := clientConn.Write([]byte(upgradeReq)); err != nil {
		t.Fatal(err)
	}

	br := bufio.NewReader(clientConn)
	statusLine, err := br.ReadString('\n')
	if err != nil {
		t.Fatalf("reading status line: %v", err)
	}
	if !strings.Contains(statusLine, "101") {
		t.Fatalf("expected 101 Switching Protocols, got %q", statusLine)
	}
	// Drain remaining headers.
	for {
		line, err := br.ReadString('\n')
		if err != nil {
			t.Fatalf("reading headers: %v", err)
		}
		if line == "\r\n" || line == "\n" {
			break
		}
	}

	// Send raw payload; expect echo.
	payload := []byte("hello-ws-proxy-test")
	if _, err := clientConn.Write(payload); err != nil {
		t.Fatal(err)
	}
	clientConn.SetReadDeadline(time.Now().Add(2 * time.Second))
	got := make([]byte, len(payload))
	if _, err := io.ReadFull(br, got); err != nil {
		t.Fatalf("reading echo: %v", err)
	}
	if !bytes.Equal(got, payload) {
		t.Errorf("echo mismatch: got %q, want %q", got, payload)
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// Zones spec tests
// ─────────────────────────────────────────────────────────────────────────────

func TestZonesSpecGet(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	p := newProxy(cfg)
	p.zoneUpdater = successfulZoneUpdater{}
	req := httptest.NewRequest(http.MethodGet, "/zones/spec.json", nil)
	w := httptest.NewRecorder()
	p.serveZonesSpecGet(w, req)
	if w.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", w.Code, w.Body.String())
	}
	if ct := w.Header().Get("Content-Type"); ct != "application/json" {
		t.Errorf("expected application/json, got %q", ct)
	}
	ack, _ := zoneAckForBytes([]byte(validTestZoneSpec))
	if got := w.Header().Get("ETag"); got != zoneETag(ack) {
		t.Fatalf("ETag = %q, want %q", got, zoneETag(ack))
	}
}

// TestZonesSpecPut_Valid runs the real file store: the shell compare-and-swap
// replaces the zone file, and both consumers acknowledge the new revision.
func TestZonesSpecPut_Valid(t *testing.T) {
	var cfg config
	ack := func(w http.ResponseWriter, _ *http.Request) {
		body, err := os.ReadFile(cfg.zoneSpecPath)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		current, _ := zoneAckForBytes(body)
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{"zone_spec": current, "level": "valid"})
	}
	consumers := startFakeServer(t, ack)
	cfg = newTestConfig(t, hostPort(consumers), "")
	cfg.notifierZonesBase = consumers.URL + "/api/zones"
	p := newProxy(cfg)

	body := []byte(validTestZoneSpec)
	req := httptest.NewRequest(http.MethodPut, "/zones/spec.json", bytes.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	base, _ := zoneAckForBytes(body)
	req.Header.Set("If-Match", zoneETag(base))
	w := httptest.NewRecorder()
	p.serveZonesSpecPut(w, req)

	if w.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", w.Code, w.Body.String())
	}
	written, err := os.ReadFile(cfg.zoneSpecPath)
	if err != nil {
		t.Errorf("spec file not written: %v", err)
	}
	var saved struct {
		Revision int `json:"revision"`
	}
	if err := json.Unmarshal(written, &saved); err != nil || saved.Revision != 2 {
		t.Fatalf("saved revision = %d, err=%v; want proxy-assigned 2", saved.Revision, err)
	}
	if backup, err := os.ReadFile(cfg.zoneSpecPath + ".bak"); err != nil || !bytes.Equal(backup, body) {
		t.Fatalf("last-good backup not kept: err=%v", err)
	}
	newAck, _ := zoneAckForBytes(written)
	if got := w.Header().Get("ETag"); got != zoneETag(newAck) {
		t.Fatalf("ETag = %q, want %q", got, zoneETag(newAck))
	}
}

func TestZonesSpecEditingDisabledWithoutPath(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	cfg.zoneSpecPath = ""
	p := newProxy(cfg)
	w := httptest.NewRecorder()
	p.serveZonesSpecGet(w, httptest.NewRequest(http.MethodGet, "/zones/spec.json", nil))
	if w.Code != http.StatusServiceUnavailable || !strings.Contains(w.Body.String(), "ZONE_SPEC_PATH") {
		t.Fatalf("GET without ZONE_SPEC_PATH = %d %s", w.Code, w.Body.String())
	}
}

func TestZonesSpecPut_PartialDeviceAckReturnsMultiStatus(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	p := newProxy(cfg)
	p.zoneUpdater = partialZoneUpdater{}

	var spec map[string]interface{}
	body := []byte(validTestZoneSpec)
	if err := json.Unmarshal(body, &spec); err != nil {
		t.Fatal(err)
	}
	req := httptest.NewRequest(http.MethodPut, "/zones/spec.json", bytes.NewReader(body))
	base, _ := zoneAckForBytes(body)
	req.Header.Set("If-Match", zoneETag(base))
	w := httptest.NewRecorder()
	p.serveZonesSpecPut(w, req)
	if w.Code != http.StatusMultiStatus {
		t.Fatalf("status = %d, want 207: %s", w.Code, w.Body.String())
	}
	if got := w.Header().Get("X-Device-Update"); got != "partial" {
		t.Fatalf("X-Device-Update = %q", got)
	}
}

func TestZonesSpecPutRequiresIfMatch(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	p := newProxy(cfg)
	p.zoneUpdater = successfulZoneUpdater{}
	w := httptest.NewRecorder()
	p.serveZonesSpecPut(w, httptest.NewRequest(http.MethodPut, "/zones/spec.json", strings.NewReader(validTestZoneSpec)))
	if w.Code != http.StatusPreconditionRequired {
		t.Fatalf("missing If-Match status = %d, want 428", w.Code)
	}
}

func TestZonesSpecPutRejectsSecondStaleEditorAndPreservesBackup(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	baseBody := []byte(validTestZoneSpec)
	updater := newMemoryZoneUpdater(t, baseBody)
	p := newProxy(cfg)
	p.zoneUpdater = updater
	baseAck, _ := zoneAckForBytes(baseBody)

	request := func() *httptest.ResponseRecorder {
		req := httptest.NewRequest(http.MethodPut, "/zones/spec.json", bytes.NewReader(baseBody))
		req.Header.Set("If-Match", zoneETag(baseAck))
		w := httptest.NewRecorder()
		p.serveZonesSpecPut(w, req)
		return w
	}
	if first := request(); first.Code != http.StatusOK {
		t.Fatalf("first editor status = %d: %s", first.Code, first.Body.String())
	}
	updater.mu.Lock()
	installedAfterFirst := append([]byte(nil), updater.body...)
	backupAfterFirst := append([]byte(nil), updater.backup...)
	updater.mu.Unlock()
	if second := request(); second.Code != http.StatusConflict {
		t.Fatalf("second stale editor status = %d, want 409: %s", second.Code, second.Body.String())
	}
	updater.mu.Lock()
	defer updater.mu.Unlock()
	if !bytes.Equal(updater.body, installedAfterFirst) {
		t.Fatal("stale editor replaced persistent current")
	}
	if !bytes.Equal(updater.backup, backupAfterFirst) || !bytes.Equal(updater.backup, baseBody) {
		t.Fatal("stale editor changed the last-good backup")
	}
}

func TestZonesStaleEditorRejectedAcrossProxyRestart(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	deviceBody := []byte(strings.Replace(validTestZoneSpec, `"revision":1`, `"revision":5`, 1))
	updater := newMemoryZoneUpdater(t, deviceBody)

	p := newProxy(cfg)
	p.zoneUpdater = updater
	w := httptest.NewRecorder()
	p.serveZonesSpecGet(w, httptest.NewRequest(http.MethodGet, "/zones/spec.json", nil))
	if w.Code != http.StatusOK || !bytes.Equal(w.Body.Bytes(), deviceBody) {
		t.Fatalf("device authority GET status=%d body=%s", w.Code, w.Body.String())
	}

	staleAck, _ := zoneAckForBytes([]byte(validTestZoneSpec))
	stale := httptest.NewRequest(http.MethodPut, "/zones/spec.json", strings.NewReader(validTestZoneSpec))
	stale.Header.Set("If-Match", zoneETag(staleAck))
	staleW := httptest.NewRecorder()
	p.serveZonesSpecPut(staleW, stale)
	if staleW.Code != http.StatusConflict {
		t.Fatalf("stale editor save status = %d, want 409", staleW.Code)
	}

	// A fresh proxy process has no in-memory revision state; it still reads the
	// same persistent revision.
	p2 := newProxy(cfg)
	p2.zoneUpdater = updater
	rebootW := httptest.NewRecorder()
	p2.serveZonesSpecGet(rebootW, httptest.NewRequest(http.MethodGet, "/zones/spec.json", nil))
	if rebootW.Code != http.StatusOK || !bytes.Equal(rebootW.Body.Bytes(), deviceBody) {
		t.Fatalf("post-reboot GET status=%d body=%s", rebootW.Code, rebootW.Body.String())
	}
	updater.mu.Lock()
	defer updater.mu.Unlock()
	if !bytes.Equal(updater.body, deviceBody) || updater.backup != nil {
		t.Fatal("stale editor altered persistent current or backup")
	}
}

func TestZonesStatusReportsBothConsumerAcks(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	p := newProxy(cfg)
	p.zoneUpdater = successfulZoneUpdater{}
	w := httptest.NewRecorder()
	p.serveZonesStatus(w, httptest.NewRequest(http.MethodGet, "/zones/status", nil))
	if w.Code != http.StatusOK {
		t.Fatalf("status = %d", w.Code)
	}
	var result deviceUpdateResult
	if err := json.Unmarshal(w.Body.Bytes(), &result); err != nil {
		t.Fatal(err)
	}
	if !result.complete() {
		t.Fatalf("incomplete status: %+v", result)
	}
}

func TestZonesSpecPut_InvalidJSON(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	p := newProxy(cfg)

	req := httptest.NewRequest(http.MethodPut, "/zones/spec.json", strings.NewReader("not-json{"))
	w := httptest.NewRecorder()
	p.serveZonesSpecPut(w, req)
	if w.Code != http.StatusBadRequest {
		t.Fatalf("expected 400, got %d", w.Code)
	}
}

func TestZonesSpecPutRejectsNonnumericCoordinate(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	p := newProxy(cfg)
	bad := strings.Replace(
		validTestZoneSpec,
		`[[0,0],[100,0],[100,100]]`,
		`[["0",0],[100,0],[100,100]]`,
		1,
	)
	req := httptest.NewRequest(http.MethodPut, "/zones/spec.json", strings.NewReader(bad))
	w := httptest.NewRecorder()
	p.serveZonesSpecPut(w, req)
	if w.Code != http.StatusBadRequest {
		t.Fatalf("nonnumeric coordinate status = %d, want 400", w.Code)
	}
}

func TestZonesSpecPut_MissingKey(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	p := newProxy(cfg)

	body, _ := json.Marshal(map[string]interface{}{"version": 1})
	req := httptest.NewRequest(http.MethodPut, "/zones/spec.json", bytes.NewReader(body))
	w := httptest.NewRecorder()
	p.serveZonesSpecPut(w, req)
	if w.Code != http.StatusBadRequest {
		t.Fatalf("expected 400, got %d", w.Code)
	}
}

func TestZonesSpecPut_VertexOutOfRange(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	p := newProxy(cfg)

	// x=2000 exceeds frame_size width 1920.
	spec := map[string]interface{}{
		"version":    1,
		"frame_size": []interface{}{1920.0, 1080.0},
		"zones": map[string]interface{}{
			"z1": map[string]interface{}{
				"polygon": []interface{}{
					[]interface{}{0.0, 0.0},
					[]interface{}{2000.0, 0.0}, // out of range
					[]interface{}{100.0, 100.0},
				},
			},
		},
		"calibration_landmarks": map[string]interface{}{},
	}
	body, _ := json.Marshal(spec)
	req := httptest.NewRequest(http.MethodPut, "/zones/spec.json", bytes.NewReader(body))
	w := httptest.NewRecorder()
	p.serveZonesSpecPut(w, req)
	if w.Code != http.StatusBadRequest {
		t.Fatalf("expected 400, got %d", w.Code)
	}
}

func TestValidateZoneSpecContractRejectsBadLandmarkTemplateHash(t *testing.T) {
	if err := validateZoneSpecContract([]byte(validTestZoneSpec)); err != nil {
		t.Fatalf("valid contract rejected: %v", err)
	}
	bad := strings.Replace(validTestZoneSpec,
		"f8348e0b1df00833cbbbd08f07abdecc10c0efb78829d7828c62a7f36d0cc549",
		"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", 1)
	if err := validateZoneSpecContract([]byte(bad)); err == nil {
		t.Fatal("landmark template hash mismatch accepted")
	}
}

func TestValidateZoneSpecContractAcceptsBoundedTemplateVariants(t *testing.T) {
	var spec zoneSpecContract
	if err := json.Unmarshal([]byte(validTestZoneSpec), &spec); err != nil {
		t.Fatal(err)
	}
	pixels := []byte{8, 7, 6, 5, 4, 3, 2, 1, 0}
	variant := zoneTemplateVariantContract{
		ID:                 "evening-reflection",
		TemplateSize:       []int{3, 3},
		TemplateAnchor:     []float64{1, 1},
		TemplateGrayBase64: base64.StdEncoding.EncodeToString(pixels),
		TemplateSHA256:     fmt.Sprintf("%x", sha256.Sum256(pixels)),
		NCCMin:             0.5,
	}
	spec.CalibrationLandmarks[0].TemplateVariants = []zoneTemplateVariantContract{variant}
	body, _ := json.Marshal(spec)
	if err := validateZoneSpecContract(body); err != nil {
		t.Fatalf("valid template variant rejected: %v", err)
	}

	spec.CalibrationLandmarks[0].TemplateVariants = []zoneTemplateVariantContract{variant, variant}
	body, _ = json.Marshal(spec)
	if err := validateZoneSpecContract(body); err == nil || !strings.Contains(err.Error(), "duplicate template variant") {
		t.Fatalf("duplicate template variant error = %v", err)
	}
}

func TestValidateZoneSpecContractBoundsTemplateVariantCount(t *testing.T) {
	var spec zoneSpecContract
	if err := json.Unmarshal([]byte(validTestZoneSpec), &spec); err != nil {
		t.Fatal(err)
	}
	pixels := []byte{8, 7, 6, 5, 4, 3, 2, 1, 0}
	variants := make([]zoneTemplateVariantContract, maximumTemplateVariantsPerLandmark+1)
	for i := range variants {
		variants[i] = zoneTemplateVariantContract{
			ID:                 fmt.Sprintf("appearance-%d", i),
			TemplateSize:       []int{3, 3},
			TemplateAnchor:     []float64{1, 1},
			TemplateGrayBase64: base64.StdEncoding.EncodeToString(pixels),
			TemplateSHA256:     fmt.Sprintf("%x", sha256.Sum256(pixels)),
			NCCMin:             0.5,
		}
	}
	spec.CalibrationLandmarks[0].TemplateVariants = variants
	body, _ := json.Marshal(spec)
	if err := validateZoneSpecContract(body); err == nil || !strings.Contains(err.Error(), "template_variants exceeds") {
		t.Fatalf("template variant bound error = %v", err)
	}
}

func TestValidateZoneSpecContractChecksAutomaticRecoveryBounds(t *testing.T) {
	var spec zoneSpecContract
	if err := json.Unmarshal([]byte(validTestZoneSpec), &spec); err != nil {
		t.Fatal(err)
	}
	spec.Calibration.AutomaticRecovery = &zoneAutomaticRecoveryContract{
		Enabled: true, MinConfidentLandmarks: spec.Calibration.MinConfidentLandmarks,
		SustainSamples: 3, MaxDisplacementPx: 30,
		MaxRotationDegrees: 4, MaxScaleDelta: 0.08, MaxResidualPx: 6,
	}
	for i := range spec.CalibrationLandmarks {
		spec.CalibrationLandmarks[i].SearchRadiusPx = 40
	}
	body, _ := json.Marshal(spec)
	if err := validateZoneSpecContract(body); err != nil {
		t.Fatalf("valid automatic recovery rejected: %v", err)
	}
	spec.CalibrationLandmarks[0].SearchRadiusPx = 20
	body, _ = json.Marshal(spec)
	if err := validateZoneSpecContract(body); err == nil || !strings.Contains(err.Error(), "automatic_recovery.max_displacement_px") {
		t.Fatalf("undersized recovery search error = %v", err)
	}
}

func TestValidateZoneSpecContractRejectsNonProportionalTap(t *testing.T) {
	bad := strings.Replace(validTestZoneSpec, `"tap_size":[320,180]`, `"tap_size":[320,200]`, 1)
	if err := validateZoneSpecContract([]byte(bad)); err == nil || !strings.Contains(err.Error(), "aspect ratio") {
		t.Fatalf("non-proportional tap error = %v", err)
	}
}

func TestValidateZoneSpecContractRejectsExtremeSearchWork(t *testing.T) {
	bad := strings.ReplaceAll(validTestZoneSpec, `"search_radius_px":84`, `"search_radius_px":1e308`)
	if err := validateZoneSpecContract([]byte(bad)); err == nil {
		t.Fatal("extreme finite search radius accepted")
	}
}

func TestValidateZoneSpecContractRejectsTooManyLandmarks(t *testing.T) {
	var spec zoneSpecContract
	if err := json.Unmarshal([]byte(validTestZoneSpec), &spec); err != nil {
		t.Fatal(err)
	}
	template := spec.CalibrationLandmarks[0]
	spec.CalibrationLandmarks = make([]zoneLandmarkContract, maximumCalibrationLandmarks+1)
	for i := range spec.CalibrationLandmarks {
		landmark := template
		landmark.Name = fmt.Sprintf("anchor_%d", i)
		spec.CalibrationLandmarks[i] = landmark
	}
	body, _ := json.Marshal(spec)
	if err := validateZoneSpecContract(body); err == nil || !strings.Contains(err.Error(), "maximum count") {
		t.Fatalf("too many landmarks error = %v", err)
	}
}

func TestValidateZoneSpecContractRejectsAggregateMatchWork(t *testing.T) {
	var spec zoneSpecContract
	if err := json.Unmarshal([]byte(validTestZoneSpec), &spec); err != nil {
		t.Fatal(err)
	}
	pixels := make([]byte, 64*64)
	for i := range pixels {
		pixels[i] = byte(i % 251)
	}
	landmark := &spec.CalibrationLandmarks[0]
	landmark.TemplateSize = []int{64, 64}
	landmark.TemplateAnchor = []float64{31, 31}
	landmark.TemplateGrayBase64 = base64.StdEncoding.EncodeToString(pixels)
	landmark.TemplateSHA256 = fmt.Sprintf("%x", sha256.Sum256(pixels))
	landmark.SearchRadiusPx = 192
	body, _ := json.Marshal(spec)
	if err := validateZoneSpecContract(body); err == nil || !strings.Contains(err.Error(), "aggregate landmark match work") {
		t.Fatalf("aggregate work error = %v", err)
	}
}

func TestValidateZoneSpecContractRejectsZeroEnergyTemplate(t *testing.T) {
	var spec zoneSpecContract
	if err := json.Unmarshal([]byte(validTestZoneSpec), &spec); err != nil {
		t.Fatal(err)
	}
	pixels := make([]byte, 9)
	landmark := &spec.CalibrationLandmarks[0]
	landmark.TemplateGrayBase64 = base64.StdEncoding.EncodeToString(pixels)
	landmark.TemplateSHA256 = fmt.Sprintf("%x", sha256.Sum256(pixels))
	body, _ := json.Marshal(spec)
	if err := validateZoneSpecContract(body); err == nil || !strings.Contains(err.Error(), "non-zero intensity variance") {
		t.Fatalf("zero-energy template error = %v", err)
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// CORS headers test
// ─────────────────────────────────────────────────────────────────────────────

func TestCORSHeaders(t *testing.T) {
	upstream := startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusOK)
		fmt.Fprint(w, "[]")
	})

	cfg := newTestConfig(t, hostPort(upstream), "")
	cfg.notifierHistoryURL = upstream.URL + "/api/events/history"
	cfg.corsOrigins = []string{"https://dash.example.com"}
	p := newProxy(cfg)
	srv := httptest.NewServer(http.HandlerFunc(p.serveEventsHistory))
	defer srv.Close()

	// Allowlisted Origin is echoed; never "*".
	req, _ := http.NewRequest(http.MethodGet, srv.URL+"/api/events/history", nil)
	req.Header.Set("Origin", "https://dash.example.com")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if v := resp.Header.Get("Access-Control-Allow-Origin"); v != "https://dash.example.com" {
		t.Errorf("expected echoed Origin, got %q", v)
	}
	if v := resp.Header.Get("Access-Control-Expose-Headers"); !strings.Contains(v, "ETag") {
		t.Errorf("expected ETag in exposed headers, got %q", v)
	}

	// Disallowed Origin gets NO Access-Control-Allow-Origin (and never "*").
	req2, _ := http.NewRequest(http.MethodGet, srv.URL+"/api/events/history", nil)
	req2.Header.Set("Origin", "https://evil.example.com")
	resp2, err := http.DefaultClient.Do(req2)
	if err != nil {
		t.Fatal(err)
	}
	resp2.Body.Close()
	if v := resp2.Header.Get("Access-Control-Allow-Origin"); v != "" {
		t.Errorf("expected no ACAO for disallowed origin, got %q", v)
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// Panic recovery test
// ─────────────────────────────────────────────────────────────────────────────

func TestRecoverMiddleware(t *testing.T) {
	panicHandler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		panic("test panic from handler")
	})
	srv := httptest.NewServer(recoverMiddleware(panicHandler))
	defer srv.Close()

	resp, err := http.Get(srv.URL + "/")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusInternalServerError {
		t.Fatalf("expected 500 after panic, got %d", resp.StatusCode)
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// Config loading tests
// ─────────────────────────────────────────────────────────────────────────────

func TestLoadConfig_Defaults(t *testing.T) {
	for _, k := range []string{"LISTEN_PORT", "LISTEN_ADDR", "MAX_SSE_CONSUMERS", "ZONE_SPEC_PATH", "STATE_DIR", "DETECTOR_URL", "GO2RTC_URL", "NOTIFIER_URL", "RECORDER_URL", "AUTH_MODE", "DASHBOARD_TOKEN", "DASHBOARD_TOKEN_FILE", "MQTT_BRIDGE_MODE", "MQTT_BROKER_HOST", "MQTT_BROKER_PORT", "MQTT_DETECTIONS_TOPIC", "MQTT_CLIENT_ID", "MQTT_USERNAME", "MQTT_PASSWORD", "MQTT_MAX_FRAME_AGE_MS", "MOBILE_EVENT_CLIP_PATH"} {
		t.Setenv(k, "")
	}
	cfg := loadConfig()
	if cfg.port != 8080 || cfg.listenAddr != "127.0.0.1" || cfg.authMode != authModeNone {
		t.Errorf("unexpected listener defaults: %s:%d auth=%s", cfg.listenAddr, cfg.port, cfg.authMode)
	}
	if cfg.maxSSEConsumers != 20 {
		t.Errorf("expected default max SSE consumers 20, got %d", cfg.maxSSEConsumers)
	}
	if cfg.zoneSpecPath != "" {
		t.Fatalf("zone editing must be off unless ZONE_SPEC_PATH is set, got %q", cfg.zoneSpecPath)
	}
	if cfg.detectorBase != defaultDetectorURL || cfg.webrtcBase != defaultGo2RTCURL || cfg.clipPlaybackBase != defaultRecorderURL {
		t.Fatalf("unexpected upstream defaults: %s %s %s", cfg.detectorBase, cfg.webrtcBase, cfg.clipPlaybackBase)
	}
	if cfg.notifierHistoryURL != defaultNotifierURL+"/api/events/history" || cfg.notifierSnoozeURL != defaultNotifierURL+"/api/snooze" {
		t.Fatalf("notifier routes not derived from the default: %s %s", cfg.notifierHistoryURL, cfg.notifierSnoozeURL)
	}
	if cfg.detectorHost != "127.0.0.1" || cfg.detectorWSPort != 9090 || cfg.go2rtcHost != "127.0.0.1" || cfg.webrtcWSPort != 1984 {
		t.Fatalf("unexpected WebSocket targets: %s:%d %s:%d", cfg.detectorHost, cfg.detectorWSPort, cfg.go2rtcHost, cfg.webrtcWSPort)
	}
	if cfg.mqttTopic != "sev/camera/detections" || cfg.mobileEventClipPath != "camera" {
		t.Fatalf("unexpected stack names: topic=%q clip path=%q", cfg.mqttTopic, cfg.mobileEventClipPath)
	}
	if cfg.effectiveMQTTBridgeMode() != mqttBridgeOff {
		t.Fatalf("default MQTT bridge mode = %q", cfg.effectiveMQTTBridgeMode())
	}
	if err := cfg.Validate(); err != nil {
		t.Fatalf("defaults must validate: %v", err)
	}
}

func TestLoadConfig_EnvOverrides(t *testing.T) {
	t.Setenv("LISTEN_PORT", "9999")
	t.Setenv("DETECTOR_URL", "http://detector:9090/")
	t.Setenv("GO2RTC_URL", "http://go2rtc:1984")
	t.Setenv("NOTIFIER_URL", "http://notifier:9093")
	t.Setenv("RECORDER_URL", "http://recorder:9996")
	t.Setenv("ZONE_SPEC_PATH", "/data/scene/zones.json")
	t.Setenv("STATE_DIR", "/data/dashboard")
	t.Setenv("MQTT_BRIDGE_MODE", "shadow")
	t.Setenv("MQTT_BROKER_HOST", "mosquitto")
	t.Setenv("MQTT_BROKER_PORT", "1884")
	cfg := loadConfig()
	if cfg.port != 9999 {
		t.Errorf("expected 9999, got %d", cfg.port)
	}
	if cfg.detectorBase != "http://detector:9090" || cfg.detectorHost != "detector" || cfg.go2rtcHost != "go2rtc" {
		t.Errorf("unexpected detector/go2rtc: %s %s %s", cfg.detectorBase, cfg.detectorHost, cfg.go2rtcHost)
	}
	if cfg.notifierEventsURL != "http://notifier:9093/api/events/stream" || cfg.mobileEventsSourceURL != "http://notifier:9093/api/events/mobile-source/v1" {
		t.Errorf("unexpected notifier routes: %s %s", cfg.notifierEventsURL, cfg.mobileEventsSourceURL)
	}
	if cfg.clipPlaybackBase != "http://recorder:9996" || cfg.zoneSpecPath != "/data/scene/zones.json" {
		t.Errorf("unexpected recorder/zone path: %s %s", cfg.clipPlaybackBase, cfg.zoneSpecPath)
	}
	if cfg.mobileFeedbackDBPath != "/data/dashboard/mobile-feedback.db" {
		t.Errorf("feedback db not under STATE_DIR: %s", cfg.mobileFeedbackDBPath)
	}
	if cfg.mqttBridgeMode != mqttBridgeShadow || cfg.mqttBrokerHost != "mosquitto" || cfg.mqttBrokerPort != 1884 {
		t.Fatalf("unexpected MQTT overrides: mode=%q host=%q port=%d", cfg.mqttBridgeMode, cfg.mqttBrokerHost, cfg.mqttBrokerPort)
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// validateFrameSize and validateZones unit tests
// ─────────────────────────────────────────────────────────────────────────────

func TestValidateFrameSize(t *testing.T) {
	cases := []struct {
		name    string
		input   interface{}
		wantErr bool
	}{
		{"valid", []interface{}{1920.0, 1080.0}, false},
		{"zero_width", []interface{}{0.0, 1080.0}, true},
		{"not_array", "bad", true},
		{"wrong_len", []interface{}{1920.0}, true},
		{"non_number", []interface{}{"w", "h"}, true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			err := validateFrameSize(tc.input)
			if tc.wantErr && err == nil {
				t.Error("expected error, got nil")
			}
			if !tc.wantErr && err != nil {
				t.Errorf("unexpected error: %v", err)
			}
		})
	}
}

func TestValidateZones(t *testing.T) {
	cases := []struct {
		name    string
		zones   interface{}
		wantErr bool
	}{
		{
			name: "valid",
			zones: map[string]interface{}{
				"motorcycle_zone": map[string]interface{}{
					"polygon": []interface{}{
						[]interface{}{0.0, 0.0},
						[]interface{}{100.0, 0.0},
						[]interface{}{50.0, 100.0},
					},
				},
				"motorcycle_buffer_zone": map[string]interface{}{
					"polygon": []interface{}{[]interface{}{0.0, 0.0}, []interface{}{200.0, 0.0}, []interface{}{200.0, 200.0}},
				},
			},
		},
		{
			name:    "not_object",
			zones:   "bad",
			wantErr: true,
		},
		{
			name: "too_few_vertices",
			zones: map[string]interface{}{
				"motorcycle_zone": map[string]interface{}{
					"polygon": []interface{}{
						[]interface{}{0.0, 0.0},
						[]interface{}{100.0, 0.0},
					},
				},
				"motorcycle_buffer_zone": map[string]interface{}{
					"polygon": []interface{}{[]interface{}{0.0, 0.0}, []interface{}{200.0, 0.0}, []interface{}{200.0, 200.0}},
				},
			},
			wantErr: true,
		},
		{
			name: "out_of_range",
			zones: map[string]interface{}{
				"motorcycle_zone": map[string]interface{}{
					"polygon": []interface{}{
						[]interface{}{0.0, 0.0},
						[]interface{}{2000.0, 0.0}, // > 1920
						[]interface{}{100.0, 100.0},
					},
				},
				"motorcycle_buffer_zone": map[string]interface{}{
					"polygon": []interface{}{[]interface{}{0.0, 0.0}, []interface{}{200.0, 0.0}, []interface{}{200.0, 200.0}},
				},
			},
			wantErr: true,
		},
		{
			name:    "nonnumeric_coordinate",
			zones:   testProxyZones([]interface{}{[]interface{}{"100", 0.0}, []interface{}{100.0, 0.0}, []interface{}{100.0, 100.0}}),
			wantErr: true,
		},
		{
			name:    "null_coordinate",
			zones:   testProxyZones([]interface{}{[]interface{}{nil, 0.0}, []interface{}{100.0, 0.0}, []interface{}{100.0, 100.0}}),
			wantErr: true,
		},
		{
			name:    "repeated_vertex",
			zones:   testProxyZones([]interface{}{[]interface{}{0.0, 0.0}, []interface{}{100.0, 0.0}, []interface{}{0.0, 0.0}, []interface{}{0.0, 100.0}}),
			wantErr: true,
		},
		{
			name:    "zero_area",
			zones:   testProxyZones([]interface{}{[]interface{}{0.0, 0.0}, []interface{}{50.0, 50.0}, []interface{}{100.0, 100.0}}),
			wantErr: true,
		},
		{
			name:    "self_intersection",
			zones:   testProxyZones([]interface{}{[]interface{}{0.0, 0.0}, []interface{}{100.0, 100.0}, []interface{}{0.0, 100.0}, []interface{}{100.0, 0.0}}),
			wantErr: true,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			err := validateZones(tc.zones, 1920, 1080)
			if tc.wantErr && err == nil {
				t.Error("expected error, got nil")
			}
			if !tc.wantErr && err != nil {
				t.Errorf("unexpected error: %v", err)
			}
		})
	}
}

func testProxyZones(motorcyclePolygon []interface{}) map[string]interface{} {
	return map[string]interface{}{
		"motorcycle_zone": map[string]interface{}{"polygon": motorcyclePolygon},
		"motorcycle_buffer_zone": map[string]interface{}{
			"polygon": []interface{}{[]interface{}{0.0, 0.0}, []interface{}{200.0, 0.0}, []interface{}{200.0, 200.0}},
		},
	}
}

// Ensure strconv is used (avoid unused import errors if compiler optimises).
var _ = strconv.Itoa
