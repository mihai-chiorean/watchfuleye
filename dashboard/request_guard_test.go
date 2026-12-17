package main

import (
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestRequestGuardInNoAuthMode(t *testing.T) {
	cfg := config{authMode: authModeNone, allowedHosts: []string{"camera-box.lan"}}
	h := newRequestGuard(cfg).Wrap(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	cases := []struct {
		name, method, host, path string
		headers                  map[string]string
		want                     int
	}{
		{"page by IP", "GET", "127.0.0.1:8080", "/", nil, 204},
		{"page by localhost", "GET", "localhost:8080", "/", nil, 204},
		{"page by IPv6", "GET", "[::1]:8080", "/", nil, 204},
		{"listed name", "GET", "camera-box.lan:8080", "/", nil, 204},
		{"rebound name", "GET", "attacker.example:8080", "/api/events/history", nil, http.StatusMisdirectedRequest},
		{"same-origin save", "PUT", "127.0.0.1:8080", "/zones/spec.json", map[string]string{"Origin": "http://127.0.0.1:8080"}, 204},
		{"fetch metadata save", "POST", "127.0.0.1:8080", "/api/snooze", map[string]string{"Sec-Fetch-Site": "same-origin"}, 204},
		{"cross-site save", "PUT", "127.0.0.1:8080", "/zones/spec.json", map[string]string{"Origin": "http://attacker.example"}, http.StatusForbidden},
		{"cross-site form, no Origin", "POST", "127.0.0.1:8080", "/api/snooze", map[string]string{"Sec-Fetch-Site": "cross-site"}, http.StatusForbidden},
		{"save with no browser context", "POST", "127.0.0.1:8080", "/api/snooze", nil, http.StatusForbidden},
		{"cross-site WebSocket", "GET", "127.0.0.1:8080", "/webrtc/api/ws", map[string]string{"Origin": "http://attacker.example", "Upgrade": "websocket", "Connection": "Upgrade"}, http.StatusForbidden},
		{"snooze link from the phone", "POST", "127.0.0.1:8080", "/api/snooze/action", nil, 204},
	}
	for _, tc := range cases {
		req := httptest.NewRequest(tc.method, tc.path, nil)
		req.Host = tc.host
		for k, v := range tc.headers {
			req.Header.Set(k, v)
		}
		w := httptest.NewRecorder()
		h.ServeHTTP(w, req)
		if w.Code != tc.want {
			t.Errorf("%s: %s %s Host=%s = %d, want %d", tc.name, tc.method, tc.path, tc.host, w.Code, tc.want)
		}
	}
}

func TestRequestGuardOffInTokenMode(t *testing.T) {
	cfg := config{authMode: authModeToken, authToken: testToken}
	h := newRequestGuard(cfg).Wrap(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusNoContent)
	}))
	req := httptest.NewRequest(http.MethodPut, "/api/v1/feedback/op-1", nil)
	req.Host = "camera-box.example"
	w := httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusNoContent {
		t.Fatalf("token mode (the app sends no Origin) = %d, want 204", w.Code)
	}
}
