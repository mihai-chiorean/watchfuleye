package main

import (
	"bytes"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

const validClientDiagnosticBody = `{"schema":"swift-edge-vision.client-diagnostic/v1","kind":"clip_failed","event_key":"camera:camera/person#at-bike-1","reason":"invalidMedia","detail":"The downloaded file was not playable video.","app_version":"0.1.0"}`

// TestClientDiagnosticsValidation covers the handler contract: a valid
// diagnostic is accepted with 204, every malformed variant is rejected with the
// documented status. Each case gets a fresh limiter so rate limiting is not
// under test here.
func TestClientDiagnosticsValidation(t *testing.T) {
	cases := []struct {
		name             string
		method           string
		body             string
		wantStatus       int
		wantBodyContains string
	}{
		{
			name:       "valid diagnostic is accepted",
			method:     http.MethodPost,
			body:       validClientDiagnosticBody,
			wantStatus: http.StatusNoContent,
		},
		{
			name:             "unknown field is rejected",
			method:           http.MethodPost,
			body:             `{"schema":"swift-edge-vision.client-diagnostic/v1","kind":"clip_failed","event_key":"event","reason":"invalidMedia","detail":"d","app_version":"0.1.0","extra":1}`,
			wantStatus:       http.StatusBadRequest,
			wantBodyContains: "validation_failed",
		},
		{
			name:             "unsupported schema is rejected",
			method:           http.MethodPost,
			body:             `{"schema":"swift-edge-vision.client-diagnostic/v9","kind":"clip_failed"}`,
			wantStatus:       http.StatusBadRequest,
			wantBodyContains: "validation_failed",
		},
		{
			name:             "unsupported kind is rejected",
			method:           http.MethodPost,
			body:             `{"schema":"swift-edge-vision.client-diagnostic/v1","kind":"crash"}`,
			wantStatus:       http.StatusBadRequest,
			wantBodyContains: "validation_failed",
		},
		{
			name:             "event_key over 256 bytes is rejected",
			method:           http.MethodPost,
			body:             `{"schema":"swift-edge-vision.client-diagnostic/v1","kind":"clip_failed","event_key":"` + strings.Repeat("k", 257) + `"}`,
			wantStatus:       http.StatusBadRequest,
			wantBodyContains: "validation_failed",
		},
		{
			name:             "reason over 64 bytes is rejected",
			method:           http.MethodPost,
			body:             `{"schema":"swift-edge-vision.client-diagnostic/v1","kind":"clip_failed","reason":"` + strings.Repeat("r", 65) + `"}`,
			wantStatus:       http.StatusBadRequest,
			wantBodyContains: "validation_failed",
		},
		{
			name:             "detail over 512 bytes is rejected",
			method:           http.MethodPost,
			body:             `{"schema":"swift-edge-vision.client-diagnostic/v1","kind":"clip_failed","detail":"` + strings.Repeat("d", 513) + `"}`,
			wantStatus:       http.StatusBadRequest,
			wantBodyContains: "validation_failed",
		},
		{
			name:             "app_version over 32 bytes is rejected",
			method:           http.MethodPost,
			body:             `{"schema":"swift-edge-vision.client-diagnostic/v1","kind":"clip_failed","app_version":"` + strings.Repeat("v", 33) + `"}`,
			wantStatus:       http.StatusBadRequest,
			wantBodyContains: "validation_failed",
		},
		{
			name:             "body over 4 KiB is rejected",
			method:           http.MethodPost,
			body:             `{"schema":"swift-edge-vision.client-diagnostic/v1","kind":"clip_failed","detail":"` + strings.Repeat("d", 4096) + `"}`,
			wantStatus:       http.StatusRequestEntityTooLarge,
			wantBodyContains: "validation_failed",
		},
		{
			name:             "invalid json is rejected",
			method:           http.MethodPost,
			body:             `{"schema":`,
			wantStatus:       http.StatusBadRequest,
			wantBodyContains: "validation_failed",
		},
		{
			name:             "wrong method is rejected",
			method:           http.MethodGet,
			body:             "",
			wantStatus:       http.StatusMethodNotAllowed,
			wantBodyContains: "method not allowed",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			api := newClientDiagnosticsAPI(time.Now)
			recorder := httptest.NewRecorder()
			request := httptest.NewRequest(tc.method, "/api/v1/client-diagnostics", strings.NewReader(tc.body))
			api.serve(recorder, request)
			if recorder.Code != tc.wantStatus {
				t.Fatalf("status=%d want=%d body=%s", recorder.Code, tc.wantStatus, recorder.Body.String())
			}
			if tc.wantBodyContains != "" && !strings.Contains(recorder.Body.String(), tc.wantBodyContains) {
				t.Fatalf("body %q does not contain %q", recorder.Body.String(), tc.wantBodyContains)
			}
		})
	}
}

// TestClientDiagnosticsLogsAcceptedDiagnostic proves an accepted diagnostic
// reaches the log at WARN with its fields, not just a 204.
func TestClientDiagnosticsLogsAcceptedDiagnostic(t *testing.T) {
	api := newClientDiagnosticsAPI(time.Now)
	var logs bytes.Buffer
	previous := slog.Default()
	slog.SetDefault(slog.New(slog.NewTextHandler(&logs, &slog.HandlerOptions{Level: slog.LevelWarn})))
	defer slog.SetDefault(previous)

	recorder := httptest.NewRecorder()
	request := httptest.NewRequest(http.MethodPost, "/api/v1/client-diagnostics", strings.NewReader(validClientDiagnosticBody))
	api.serve(recorder, request)
	if recorder.Code != http.StatusNoContent {
		t.Fatalf("status=%d body=%s", recorder.Code, recorder.Body.String())
	}
	line := logs.String()
	for _, want := range []string{
		"msg=client_diagnostic",
		"kind=clip_failed",
		"event_key=camera:camera/person#at-bike-1",
		"reason=invalidMedia",
		"app_version=0.1.0",
	} {
		if !strings.Contains(line, want) {
			t.Fatalf("log line %q does not contain %q", line, want)
		}
	}
}

// TestClientDiagnosticsRateLimitPerClientIP proves the 30-per-minute window is
// per client IP and slides: the 31st post in the window is 429, another client
// is unaffected, and the window frees up after a minute.
func TestClientDiagnosticsRateLimitPerClientIP(t *testing.T) {
	var nowNano atomic.Int64
	nowNano.Store(time.Date(2026, 11, 5, 12, 0, 0, 0, time.UTC).UnixNano())
	api := newClientDiagnosticsAPI(func() time.Time { return time.Unix(0, nowNano.Load()) })

	var spoof atomic.Int64
	post := func(ip string) int {
		recorder := httptest.NewRecorder()
		request := httptest.NewRequest(http.MethodPost, "/api/v1/client-diagnostics", strings.NewReader(validClientDiagnosticBody))
		request.RemoteAddr = ip + ":40000"
		// A forged X-Forwarded-For must not give a client a fresh window.
		request.Header.Set("X-Forwarded-For", fmt.Sprintf("203.0.113.%d", spoof.Add(1)%250))
		api.serve(recorder, request)
		return recorder.Code
	}

	for i := 0; i < 30; i++ {
		if code := post("198.51.100.10"); code != http.StatusNoContent {
			t.Fatalf("post %d: status=%d", i+1, code)
		}
	}
	if code := post("198.51.100.10"); code != http.StatusTooManyRequests {
		t.Fatalf("31st post within the window: status=%d", code)
	}
	if code := post("198.51.100.11"); code != http.StatusNoContent {
		t.Fatalf("a second client must not inherit the first client's window: status=%d", code)
	}
	nowNano.Add(int64(61 * time.Second))
	if code := post("198.51.100.10"); code != http.StatusNoContent {
		t.Fatalf("post after the window rolled over: status=%d", code)
	}
}

// TestClientDiagnosticsRouteIsWired fails if the route is removed or shadowed:
// the static catch-all answers POST with 405 ("method not allowed"), so a 204
// proves POST reached the diagnostics handler. Wrong-method 405s are covered by
// TestClientDiagnosticsValidation at the handler level.
func TestClientDiagnosticsRouteIsWired(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	mux := buildMux(cfg, newAuthMiddleware(cfg))
	srv := httptest.NewServer(mux)
	defer srv.Close()

	response, err := http.Post(srv.URL+"/api/v1/client-diagnostics", "application/json", strings.NewReader(validClientDiagnosticBody))
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	body, _ := io.ReadAll(response.Body)
	if response.StatusCode != http.StatusNoContent {
		t.Fatalf("POST status=%d body=%s", response.StatusCode, body)
	}
}
