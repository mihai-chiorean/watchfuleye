package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestNativeLiveRoutesAnswerTypedUnavailable(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	mux := buildMux(cfg, newAuthMiddleware(cfg))
	for _, req := range []*http.Request{
		httptest.NewRequest(http.MethodGet, "/api/v1/live/turn-credentials", nil),
		httptest.NewRequest(http.MethodPost, "/api/v1/live/whep", strings.NewReader("v=0\r\n")),
	} {
		w := httptest.NewRecorder()
		mux.ServeHTTP(w, req)
		if w.Code != http.StatusServiceUnavailable {
			t.Fatalf("%s %s = %d, want 503", req.Method, req.URL.Path, w.Code)
		}
		if w.Header().Get("Cache-Control") != "no-store" {
			t.Errorf("%s: Cache-Control = %q", req.URL.Path, w.Header().Get("Cache-Control"))
		}
		var body struct {
			Schema string `json:"schema"`
			Error  struct {
				Code string `json:"code"`
			} `json:"error"`
		}
		if err := json.Unmarshal(w.Body.Bytes(), &body); err != nil || body.Schema != "swift-edge-vision.error/v1" || body.Error.Code != "native_live_unavailable" {
			t.Errorf("%s: body = %s", req.URL.Path, w.Body.String())
		}
	}

	w := httptest.NewRecorder()
	mux.ServeHTTP(w, httptest.NewRequest(http.MethodGet, "/api/v1/bootstrap", nil))
	var boot mobileBootstrap
	if err := json.Unmarshal(w.Body.Bytes(), &boot); err != nil {
		t.Fatal(err)
	}
	if boot.Capabilities.NativeLive.Enabled || boot.Capabilities.NativeLive.Status != "disabled" {
		t.Errorf("native_live = %+v, want disabled", boot.Capabilities.NativeLive)
	}
}
