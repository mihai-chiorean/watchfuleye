package main

import (
	"bufio"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// TestServeEventsStream proxies /api/events/stream to a stub notifier upstream
// and verifies each SSE frame is flushed to the client immediately.
func TestServeEventsStream(t *testing.T) {
	sseConsumerCount.Store(0)

	sent := make(chan struct{})
	upstream := startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		if !strings.HasSuffix(r.URL.Path, "/api/events/stream") {
			t.Errorf("upstream got unexpected path %q", r.URL.Path)
		}
		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		fl, ok := w.(http.Flusher)
		if !ok {
			t.Fatal("upstream not a flusher")
		}
		// Emit one event, flush, then hold the connection until the client leaves.
		_, _ = w.Write([]byte("data: {\"type\":\"present\"}\n\n"))
		fl.Flush()
		close(sent)
		<-r.Context().Done()
	})

	cfg := newTestConfig(t, "", "")
	cfg.notifierEventsURL = upstream.URL + "/api/events/stream"
	p := newProxy(cfg)

	proxySrv := httptest.NewServer(http.HandlerFunc(p.serveEventsStream))
	defer proxySrv.Close()

	req, _ := http.NewRequest(http.MethodGet, proxySrv.URL+"/api/events/stream", nil)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusOK {
		t.Fatalf("got %d, want 200", resp.StatusCode)
	}
	if ct := resp.Header.Get("Content-Type"); !strings.Contains(ct, "event-stream") {
		t.Errorf("content-type = %q, want event-stream", ct)
	}

	// The first frame must arrive promptly (immediate flush, not buffered).
	select {
	case <-sent:
	case <-time.After(2 * time.Second):
		t.Fatal("upstream never produced the event")
	}

	line := make(chan string, 1)
	go func() {
		br := bufio.NewReader(resp.Body)
		s, _ := br.ReadString('\n')
		line <- s
	}()
	select {
	case got := <-line:
		if !strings.Contains(got, "data:") {
			t.Errorf("first flushed line = %q, want an SSE data frame", got)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("client did not receive a flushed frame in time")
	}
}

// TestServeEventsHistory proxies /api/events/history to a stub notifier
// upstream, verifies the derived history URL is hit (with the query string
// forwarded) and the JSON body is returned to the client.
func TestServeEventsHistory(t *testing.T) {
	const body = `[{"event_id":"e1","kind":"gone","at":"2026-01-20T00:00:00Z"}]`
	upstream := startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		if !strings.HasSuffix(r.URL.Path, "/api/events/history") {
			t.Errorf("upstream got unexpected path %q", r.URL.Path)
		}
		if got := r.URL.Query().Get("limit"); got != "50" {
			t.Errorf("limit query = %q, want 50 (forwarded)", got)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(body))
	})

	cfg := newTestConfig(t, "", "")
	cfg.notifierHistoryURL = upstream.URL + "/api/events/history"
	p := newProxy(cfg)

	proxySrv := httptest.NewServer(http.HandlerFunc(p.serveEventsHistory))
	defer proxySrv.Close()

	resp, err := http.Get(proxySrv.URL + "/api/events/history?limit=50&since=2026-01-19T00:00:00Z")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("got %d, want 200", resp.StatusCode)
	}
	buf := make([]byte, len(body))
	n, _ := resp.Body.Read(buf)
	if string(buf[:n]) != body {
		t.Errorf("body = %q, want %q", string(buf[:n]), body)
	}
}

// TestHistoryURLDerivation verifies the notifier routes are derived from
// NOTIFIER_URL.
func TestHistoryURLDerivation(t *testing.T) {
	t.Setenv("NOTIFIER_URL", "http://notifier:9093/")
	cfg := loadConfig()
	if got, want := cfg.notifierHistoryURL, "http://notifier:9093/api/events/history"; got != want {
		t.Fatalf("derived history URL = %q, want %q", got, want)
	}
	if got, want := cfg.notifierObservationURL, "http://notifier:9093/api/presence/motorcycle-observation"; got != want {
		t.Fatalf("derived observation URL = %q, want %q", got, want)
	}
	if got, want := cfg.mobileEventsSourceURL, "http://notifier:9093/api/events/mobile-source/v1"; got != want {
		t.Fatalf("derived mobile source URL = %q, want %q", got, want)
	}
}

func TestServeMotorcycleObservation(t *testing.T) {
	const body = `{"schema":"swift-edge-vision.motorcycle-observation-runtime/v1","mode":"shadow"}`
	upstream := startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/presence/motorcycle-observation" {
			t.Errorf("upstream path = %q", r.URL.Path)
			http.Error(w, "unexpected path", http.StatusNotFound)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(body))
	})
	cfg := newTestConfig(t, "", "")
	cfg.notifierObservationURL = upstream.URL + "/api/presence/motorcycle-observation"
	recorder := httptest.NewRecorder()
	newProxy(cfg).serveMotorcycleObservation(recorder, httptest.NewRequest(http.MethodGet, "/api/presence/motorcycle-observation", nil))
	if recorder.Code != http.StatusOK || strings.TrimSpace(recorder.Body.String()) != body {
		t.Fatalf("response=%d %q", recorder.Code, recorder.Body.String())
	}
}

func TestServeEventsStream_MethodNotAllowed(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	p := newProxy(cfg)
	req := httptest.NewRequest(http.MethodPost, "/api/events/stream", nil)
	w := httptest.NewRecorder()
	p.serveEventsStream(w, req)
	if w.Code != http.StatusMethodNotAllowed {
		t.Fatalf("POST events stream: got %d, want 405", w.Code)
	}
}

// TestBuildMux_AuthEnforced verifies that with AUTH_MODE=token the mux
// rejects unauthenticated data requests but still serves the static UI shell.
func TestBuildMux_AuthEnforced(t *testing.T) {
	upstream := startFakeServer(t, func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte("[]"))
	})

	cfg := newTestConfig(t, hostPort(upstream), hostPort(upstream))
	cfg.notifierHistoryURL = upstream.URL + "/api/events/history"

	const tok = testToken
	mw := tokenMiddleware()

	mux := buildMux(cfg, mw)
	srv := httptest.NewServer(recoverMiddleware(mux))
	defer srv.Close()

	// Static shell is public.
	if code := getCode(t, srv.URL+"/", ""); code != http.StatusOK {
		t.Errorf("static / should be public, got %d", code)
	}

	// Data route without a token => 401.
	if code := getCode(t, srv.URL+"/api/events/history", ""); code != http.StatusUnauthorized {
		t.Errorf("/api/events/history unauth should be 401, got %d", code)
	}
	if code := getCode(t, srv.URL+"/api/presence/motorcycle-observation", ""); code != http.StatusUnauthorized {
		t.Errorf("motorcycle observation status unauth should be 401, got %d", code)
	}

	// The zone save route without a token => 401 (NOT reachable unauth).
	if code := putCode(t, srv.URL+"/zones/spec.json", ""); code != http.StatusUnauthorized {
		t.Errorf("PUT /zones/spec.json unauth should be 401, got %d", code)
	}

	// Data route with a valid allowlisted token => proxied (200).
	if code := getCode(t, srv.URL+"/api/events/history", tok); code != http.StatusOK {
		t.Errorf("/api/events/history with valid token should be 200, got %d", code)
	}
}

func TestBuildMux_LegacyEventShortcutsRemoved(t *testing.T) {
	detectorCalls := 0
	upstream := startFakeServer(t, func(w http.ResponseWriter, _ *http.Request) {
		detectorCalls++
		w.WriteHeader(http.StatusOK)
	})

	cfg := newTestConfig(t, hostPort(upstream), "")
	mux := buildMux(cfg, &authMiddleware{})
	srv := httptest.NewServer(recoverMiddleware(mux))
	defer srv.Close()

	for _, path := range []string{
		"/events",
		"/events/550e8400-e29b-41d4-a716-446655440000/clip.mp4",
	} {
		if code := getCode(t, srv.URL+path, ""); code != http.StatusNotFound {
			t.Errorf("GET %s: got %d, want 404", path, code)
		}
	}
	if detectorCalls != 0 {
		t.Fatalf("removed shortcuts contacted detector %d times", detectorCalls)
	}
}

func getCode(t *testing.T, url, token string) int {
	t.Helper()
	req, _ := http.NewRequest(http.MethodGet, url, nil)
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	return resp.StatusCode
}

func putCode(t *testing.T, url, token string) int {
	t.Helper()
	req, _ := http.NewRequest(http.MethodPut, url, strings.NewReader("{}"))
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	return resp.StatusCode
}
