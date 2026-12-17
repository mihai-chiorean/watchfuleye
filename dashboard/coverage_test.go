// coverage_test.go — targeted tests for uncovered branches.
package main

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// ─────────────────────────────────────────────────────────────────────────────
// isWSUpgrade
// ─────────────────────────────────────────────────────────────────────────────

func TestIsWSUpgrade(t *testing.T) {
	cases := []struct {
		name    string
		upgrade string
		conn    string
		want    bool
	}{
		{"ws", "websocket", "Upgrade", true},
		{"ws_mixed_case", "WebSocket", "keep-alive, Upgrade", true},
		{"no_upgrade_hdr", "", "Upgrade", false},
		{"no_conn_hdr", "websocket", "keep-alive", false},
		{"empty", "", "", false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			r := httptest.NewRequest(http.MethodGet, "/", nil)
			if tc.upgrade != "" {
				r.Header.Set("Upgrade", tc.upgrade)
			}
			if tc.conn != "" {
				r.Header.Set("Connection", tc.conn)
			}
			if got := isWSUpgrade(r); got != tc.want {
				t.Errorf("isWSUpgrade = %v, want %v", got, tc.want)
			}
		})
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// serveDetector — REST path (non-WS, non-stream)
// ─────────────────────────────────────────────────────────────────────────────

func TestServeDetector_REST(t *testing.T) {
	upstream := startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/metrics" {
			t.Errorf("unexpected upstream path: %s", r.URL.Path)
		}
		w.Header().Set("Content-Type", "text/plain")
		fmt.Fprint(w, "# metrics")
	})

	cfg := newTestConfig(t, hostPort(upstream), "")
	p := newProxy(cfg)
	srv := httptest.NewServer(http.HandlerFunc(p.serveDetector))
	defer srv.Close()

	resp, err := http.Get(srv.URL + "/detector/metrics")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(resp.Body)
	if !strings.Contains(string(body), "metrics") {
		t.Errorf("expected metrics body, got %q", string(body))
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// serveDetector — SSE path
// ─────────────────────────────────────────────────────────────────────────────

func TestServeDetector_SSEPath(t *testing.T) {
	sseConsumerCount.Store(0)

	upstream := startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		if f, ok := w.(http.Flusher); ok {
			f.Flush()
		}
		fmt.Fprint(w, "data: {\"frameNum\":42}\n\n")
		if f, ok := w.(http.Flusher); ok {
			f.Flush()
		}
		<-r.Context().Done()
	})

	cfg := newTestConfig(t, hostPort(upstream), "")
	p := newProxy(cfg)
	srv := httptest.NewServer(http.HandlerFunc(p.serveDetector))
	defer srv.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, srv.URL+"/detector/api/detections/stream", nil)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()

	buf := make([]byte, 256)
	n, _ := resp.Body.Read(buf)
	if n == 0 {
		t.Error("expected to read SSE data from detector path")
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// serveWebRTC — REST path (WHEP POST)
// ─────────────────────────────────────────────────────────────────────────────

func TestServeWebRTC_REST(t *testing.T) {
	upstream := startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost {
			t.Errorf("expected POST, got %s", r.Method)
		}
		w.Header().Set("Content-Type", "application/sdp")
		w.Header().Set("ETag", `"v1"`)
		w.Header().Set("Location", "/resource/1")
		w.Header().Set("X-SEV-Stream-Epoch", "de305d54-75b4-431b-adb2-eb6b9e546014")
		w.Header().Set("Cache-Control", "no-store")
		w.WriteHeader(http.StatusCreated)
		fmt.Fprint(w, "v=0\r\n")
	})

	cfg := newTestConfig(t, "", hostPort(upstream))
	p := newProxy(cfg)
	srv := httptest.NewServer(http.HandlerFunc(p.serveWebRTC))
	defer srv.Close()

	resp, err := http.Post(srv.URL+"/webrtc/api/webrtc?src=camera", "application/sdp", strings.NewReader("offer-sdp"))
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("expected 201, got %d", resp.StatusCode)
	}
	if v := resp.Header.Get("ETag"); v != `"v1"` {
		t.Errorf("ETag not preserved: %q", v)
	}
	if v := resp.Header.Get("Location"); v != "/resource/1" {
		t.Errorf("Location not preserved: %q", v)
	}
	if v := resp.Header.Get("X-SEV-Stream-Epoch"); v != "de305d54-75b4-431b-adb2-eb6b9e546014" {
		t.Errorf("producer epoch not preserved: %q", v)
	}
	if v := resp.Header.Get("Cache-Control"); v != "no-store" {
		t.Errorf("Cache-Control not preserved: %q", v)
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// buildMux smoke test
// ─────────────────────────────────────────────────────────────────────────────

func TestBuildMux_Smoke(t *testing.T) {
	upstream := startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		fmt.Fprint(w, "[]")
	})

	cfg := newTestConfig(t, hostPort(upstream), hostPort(upstream))
	mux := buildMux(cfg, newAuthMiddleware(cfg))
	srv := httptest.NewServer(recoverMiddleware(mux))
	defer srv.Close()

	// Static root must return 200.
	resp, err := http.Get(srv.URL + "/")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Errorf("/ expected 200, got %d", resp.StatusCode)
	}

	// Zones spec must return 200 (file created by newTestConfig).
	resp2, err := http.Get(srv.URL + "/zones/spec.json")
	if err != nil {
		t.Fatal(err)
	}
	resp2.Body.Close()
	if resp2.StatusCode != http.StatusOK {
		t.Errorf("/zones/spec.json expected 200, got %d", resp2.StatusCode)
	}

	// There is no scene-event route.
	resp3, err := http.Get(srv.URL + "/api/scene-events")
	if err != nil {
		t.Fatal(err)
	}
	resp3.Body.Close()
	if resp3.StatusCode != http.StatusNotFound {
		t.Errorf("/api/scene-events expected 404, got %d", resp3.StatusCode)
	}

	// Device signaling routes are not part of this server.
	for _, path := range []string{"/api/devices", "/ws/device", "/ws/viewer"} {
		resp, err := http.Get(srv.URL + path)
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		if resp.StatusCode != http.StatusNotFound {
			t.Errorf("%s (no signaling routes) expected 404, got %d", path, resp.StatusCode)
		}
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// serveZonesBaseline — no go2rtc, no fallback file → 404
// ─────────────────────────────────────────────────────────────────────────────

func TestServeZonesBaseline_NoFallback(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	// No baseline files exist in the temp staticRoot.
	p := newProxy(cfg)

	req := httptest.NewRequest(http.MethodGet, "/zones/baseline.jpg", nil)
	w := httptest.NewRecorder()
	p.serveZonesBaseline(w, req)

	// Without any file and go2rtc unreachable, must return 404.
	if w.Code != http.StatusNotFound {
		t.Errorf("expected 404, got %d", w.Code)
	}
}

func TestServeZonesBaseline_ServesRecentCachedFrame(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	// A frame fetched less than a minute ago sits in STATE_DIR; go2rtc is
	// unreachable, so the cached frame is served without a refresh.
	jpegData := append([]byte{0xff, 0xd8, 0xff}, make([]byte, 1024)...)
	if err := os.WriteFile(filepath.Join(cfg.stateDir, "baseline-current.jpg"), jpegData, 0o644); err != nil {
		t.Fatal(err)
	}

	p := newProxy(cfg)
	req := httptest.NewRequest(http.MethodGet, "/zones/baseline.jpg", nil)
	w := httptest.NewRecorder()
	p.serveZonesBaseline(w, req)

	if w.Code != http.StatusOK {
		t.Fatalf("expected 200 with a cached frame, got %d", w.Code)
	}
	if ct := w.Header().Get("Content-Type"); ct != "image/jpeg" {
		t.Errorf("expected image/jpeg, got %q", ct)
	}
	if _, err := os.Stat(filepath.Join(cfg.staticRoot, "baseline-current.jpg")); !os.IsNotExist(err) {
		t.Errorf("baseline cache must not be written under STATIC_ROOT")
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// refreshBaseline — go2rtc returns valid JPEG → file is cached
// ─────────────────────────────────────────────────────────────────────────────

func TestRefreshBaseline_WritesCachedFile(t *testing.T) {
	jpegPayload := append([]byte{0xff, 0xd8, 0xff}, make([]byte, 1024)...)
	fakeGo2rtc := startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "image/jpeg")
		w.WriteHeader(http.StatusOK)
		w.Write(jpegPayload) //nolint:errcheck
	})

	cfg := newTestConfig(t, "", hostPort(fakeGo2rtc))
	docsZoneDir := filepath.Join(cfg.staticRoot, "docs", "zones")
	if err := os.MkdirAll(docsZoneDir, 0o755); err != nil {
		t.Fatal(err)
	}
	cached := filepath.Join(docsZoneDir, "baseline-current.jpg")

	refreshBaseline(cfg, cached)

	if _, err := os.Stat(cached); err != nil {
		t.Errorf("cached file not written: %v", err)
	}
}

func TestServeZonesBaselineFreshForcesCurrentSnapshot(t *testing.T) {
	jpegPayload := append([]byte{0xff, 0xd8, 0xff}, make([]byte, 1024)...)
	requests := 0
	fakeGo2rtc := startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		requests++
		w.Header().Set("Content-Type", "image/jpeg")
		w.WriteHeader(http.StatusOK)
		w.Write(jpegPayload) //nolint:errcheck
	})

	cfg := newTestConfig(t, "", hostPort(fakeGo2rtc))
	docsZoneDir := filepath.Join(cfg.staticRoot, "docs", "zones")
	if err := os.MkdirAll(docsZoneDir, 0o755); err != nil {
		t.Fatal(err)
	}
	cached := filepath.Join(docsZoneDir, "baseline-current.jpg")
	if err := os.WriteFile(cached, jpegPayload, 0o644); err != nil {
		t.Fatal(err)
	}

	p := newProxy(cfg)
	w := httptest.NewRecorder()
	p.serveZonesBaseline(w, httptest.NewRequest(http.MethodGet, "/zones/baseline.jpg?fresh=1", nil))
	if w.Code != http.StatusOK || requests != 1 {
		t.Fatalf("fresh baseline status=%d refresh requests=%d, want 200/1", w.Code, requests)
	}
}

func TestServeZonesBaselineFreshFailsClosedInsteadOfServingOldCache(t *testing.T) {
	jpegPayload := append([]byte{0xff, 0xd8, 0xff}, make([]byte, 1024)...)
	fakeGo2rtc := startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "camera unavailable", http.StatusServiceUnavailable)
	})

	cfg := newTestConfig(t, "", hostPort(fakeGo2rtc))
	docsZoneDir := filepath.Join(cfg.staticRoot, "docs", "zones")
	if err := os.MkdirAll(docsZoneDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(docsZoneDir, "baseline-current.jpg"), jpegPayload, 0o644); err != nil {
		t.Fatal(err)
	}

	p := newProxy(cfg)
	w := httptest.NewRecorder()
	p.serveZonesBaseline(w, httptest.NewRequest(http.MethodGet, "/zones/baseline.jpg?fresh=1", nil))
	if w.Code != http.StatusServiceUnavailable {
		t.Fatalf("fresh baseline status=%d, want 503 instead of stale cache", w.Code)
	}
}

// refreshBaseline — go2rtc returns non-JPEG → no file written.
func TestRefreshBaseline_BadContent(t *testing.T) {
	fakeGo2rtc := startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "image/jpeg")
		w.WriteHeader(http.StatusOK)
		w.Write([]byte("not-a-jpeg")) //nolint:errcheck
	})

	cfg := newTestConfig(t, "", hostPort(fakeGo2rtc))
	docsZoneDir := filepath.Join(cfg.staticRoot, "docs", "zones")
	if err := os.MkdirAll(docsZoneDir, 0o755); err != nil {
		t.Fatal(err)
	}
	cached := filepath.Join(docsZoneDir, "baseline-current.jpg")

	refreshBaseline(cfg, cached)

	// File must NOT be written for invalid content.
	if _, err := os.Stat(cached); err == nil {
		t.Error("expected no cached file for invalid JPEG content")
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// proxySimple — upstream error → 502
// ─────────────────────────────────────────────────────────────────────────────

func TestProxySimple_UpstreamError(t *testing.T) {
	cfg := newTestConfig(t, "127.0.0.1:1", "") // port 1 refuses connections
	p := newProxy(cfg)

	req := httptest.NewRequest(http.MethodGet, "/proxy-error", nil)
	w := httptest.NewRecorder()
	p.proxySimple(w, req, "http://127.0.0.1:1/example")

	if w.Code != http.StatusBadGateway {
		t.Fatalf("expected 502 on upstream error, got %d", w.Code)
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// logMiddleware
// ─────────────────────────────────────────────────────────────────────────────

func TestLogMiddleware(t *testing.T) {
	inner := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusTeapot)
	})
	srv := httptest.NewServer(logMiddleware(inner))
	defer srv.Close()

	resp, err := http.Get(srv.URL + "/test")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusTeapot {
		t.Fatalf("expected 418, got %d", resp.StatusCode)
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// writeSpecAtomic — bad path → error
// ─────────────────────────────────────────────────────────────────────────────

func TestWriteSpecAtomic_BadDir(t *testing.T) {
	spec := map[string]interface{}{"version": 1}
	err := writeSpecAtomic("/this-dir-does-not-exist/spec.json", spec)
	if err == nil {
		t.Error("expected error writing to nonexistent directory")
	}
}

// toFloat — integer branch
func TestToFloat_Int(t *testing.T) {
	if got := toFloat(42); got != 42.0 {
		t.Errorf("expected 42.0, got %v", got)
	}
	if got := toFloat("bad"); got != 0.0 {
		t.Errorf("expected 0.0 for bad input, got %v", got)
	}
}
