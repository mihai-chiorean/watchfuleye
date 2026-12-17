package main

import (
	"bufio"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// recordingUpstream counts requests and keeps their raw queries.
type recordingUpstream struct {
	mu      sync.Mutex
	queries []string
	paths   []string
	srv     *httptest.Server
}

func newRecordingUpstream(t *testing.T) *recordingUpstream {
	u := &recordingUpstream{}
	u.srv = startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		u.mu.Lock()
		u.queries = append(u.queries, r.URL.RawQuery)
		u.paths = append(u.paths, r.Method+" "+r.URL.Path)
		u.mu.Unlock()
		if strings.HasSuffix(r.URL.Path, "/stream") {
			w.Header().Set("Content-Type", "text/event-stream")
			_, _ = w.Write([]byte("data: {}\n\n"))
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte("{}"))
	})
	return u
}

func (u *recordingUpstream) snapshot() ([]string, []string) {
	u.mu.Lock()
	defer u.mu.Unlock()
	return append([]string(nil), u.paths...), append([]string(nil), u.queries...)
}

// An unauthenticated OPTIONS request must never reach the detector: before
// the fix it streamed detections without a token.
func TestOptionsDoesNotReachDetectorWithoutToken(t *testing.T) {
	up := newRecordingUpstream(t)
	cfg := newTestConfig(t, hostPort(up.srv), "")
	cfg.authMode, cfg.authToken = authModeToken, testToken
	mux := buildMux(cfg, newAuthMiddleware(cfg))

	for _, upgrade := range []bool{false, true} {
		req := httptest.NewRequest(http.MethodOptions, "/detector/api/detections/stream", nil)
		if upgrade {
			req.Header.Set("Upgrade", "websocket")
			req.Header.Set("Connection", "Upgrade")
		}
		w := httptest.NewRecorder()
		mux.ServeHTTP(w, req)
		if w.Code != http.StatusMethodNotAllowed {
			t.Fatalf("OPTIONS (upgrade=%v) = %d, want 405", upgrade, w.Code)
		}
	}
	if paths, _ := up.snapshot(); len(paths) != 0 {
		t.Fatalf("OPTIONS reached the detector: %v", paths)
	}
}

// The detector is read-only through the dashboard except the registration
// sample the zone editor asks for.
func TestDetectorProxyAllowsOnlyReadsAndTheRegistrationSample(t *testing.T) {
	up := newRecordingUpstream(t)
	cfg := newTestConfig(t, hostPort(up.srv), "")
	mux := buildMux(cfg, newAuthMiddleware(cfg))
	cases := []struct {
		method, path string
		want         int
	}{
		{http.MethodGet, "/detector/healthz", http.StatusOK},
		{http.MethodHead, "/detector/healthz", http.StatusOK},
		{http.MethodPost, "/detector/api/zones/registration/sample", http.StatusOK},
		{http.MethodPost, "/detector/api/zones/reload", http.StatusMethodNotAllowed},
		{http.MethodPut, "/detector/healthz", http.StatusMethodNotAllowed},
		{http.MethodDelete, "/detector/api/zones/registration", http.StatusMethodNotAllowed},
		{http.MethodPost, "/detector/api/detections/stream", http.StatusMethodNotAllowed},
	}
	for _, tc := range cases {
		w := httptest.NewRecorder()
		mux.ServeHTTP(w, httptest.NewRequest(tc.method, tc.path, nil))
		if w.Code != tc.want {
			t.Errorf("%s %s = %d, want %d", tc.method, tc.path, w.Code, tc.want)
		}
	}
	paths, _ := up.snapshot()
	for _, p := range paths {
		if strings.HasPrefix(p, "PUT ") || strings.HasPrefix(p, "DELETE ") || p == "POST /api/zones/reload" || p == "POST /api/detections/stream" {
			t.Fatalf("refused request reached the detector: %v", paths)
		}
	}
}

// A WebSocket path that decodes to CR/LF must not reach the hand-written
// upstream handshake (header/request injection). Before the fix the decoded
// path was written into the request line.
func TestWebSocketTunnelRejectsControlCharactersInTarget(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	var got atomic.Value
	got.Store("")
	go func() {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		_ = conn.SetReadDeadline(time.Now().Add(time.Second))
		line, _ := bufio.NewReader(conn).ReadString('\n')
		got.Store(line)
	}()
	cfg := newTestConfig(t, ln.Addr().String(), "")
	mux := buildMux(cfg, newAuthMiddleware(cfg))

	for _, target := range []string{
		"/detector/x%0d%0aX-Injected:%201",
		"/detector/x%20HTTP/1.1%0d%0a%0d%0aGET%20/admin",
	} {
		req := httptest.NewRequest(http.MethodGet, target, nil)
		req.Header.Set("Upgrade", "websocket")
		req.Header.Set("Connection", "Upgrade")
		w := httptest.NewRecorder()
		mux.ServeHTTP(w, req)
		if w.Code != http.StatusBadRequest {
			t.Errorf("GET %s upgrade = %d, want 400", target, w.Code)
		}
	}
	time.Sleep(50 * time.Millisecond)
	if line := got.Load().(string); line != "" {
		t.Fatalf("an injected target reached the upstream: %q", line)
	}
}

// access_token authenticates the viewer and must never be forwarded.
func TestAccessTokenIsNotForwardedUpstream(t *testing.T) {
	up := newRecordingUpstream(t)
	cfg := newTestConfig(t, hostPort(up.srv), "")
	cfg.authMode, cfg.authToken = authModeToken, testToken
	cfg.notifierEventsURL = up.srv.URL + "/api/events/stream"
	cfg.notifierHistoryURL = up.srv.URL + "/api/events/history"
	mux := buildMux(cfg, newAuthMiddleware(cfg))
	for _, target := range []string{
		"/api/events/history?limit=5&access_token=" + testToken,
		"/api/events/stream?access_token=" + testToken,
		"/detector/api/detections/stream?access_token=" + testToken,
		"/detector/healthz?access_token=" + testToken,
	} {
		w := httptest.NewRecorder()
		mux.ServeHTTP(w, httptest.NewRequest(http.MethodGet, target, nil))
		if w.Code != http.StatusOK {
			t.Fatalf("GET %s = %d", target, w.Code)
		}
	}
	paths, queries := up.snapshot()
	if len(queries) != 4 {
		t.Fatalf("expected 4 upstream requests, got %v", paths)
	}
	for i, q := range queries {
		if strings.Contains(q, "access_token") || strings.Contains(q, testToken) {
			t.Errorf("%s forwarded the token: %q", paths[i], q)
		}
	}
	if queries[0] != "limit=5" {
		t.Errorf("other query parameters must survive: %q", queries[0])
	}
}

// Upstream failures must not echo internal addresses to clients.
func TestUpstreamErrorsDoNotRevealAddresses(t *testing.T) {
	cfg := newTestConfig(t, "127.0.0.1:1", "")
	cfg.notifierHistoryURL = "http://127.0.0.1:1/api/events/history"
	mux := buildMux(cfg, newAuthMiddleware(cfg))
	for _, target := range []string{"/detector/healthz", "/detector/api/detections/stream", "/api/events/history", "/api/events/stream"} {
		w := httptest.NewRecorder()
		mux.ServeHTTP(w, httptest.NewRequest(http.MethodGet, target, nil))
		if w.Code != http.StatusBadGateway || strings.Contains(w.Body.String(), "127.0.0.1") {
			t.Errorf("GET %s = %d %q", target, w.Code, w.Body.String())
		}
	}
	req := httptest.NewRequest(http.MethodGet, "/detector/api/ws", nil)
	req.Header.Set("Upgrade", "websocket")
	req.Header.Set("Connection", "Upgrade")
	w := httptest.NewRecorder()
	mux.ServeHTTP(w, req)
	if strings.Contains(w.Body.String(), "127.0.0.1") {
		t.Errorf("WebSocket dial error revealed the address: %q", w.Body.String())
	}
}
