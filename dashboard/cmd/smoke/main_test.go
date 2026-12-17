package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

func TestSmokeChecks(t *testing.T) {
	mux := http.NewServeMux()
	mux.HandleFunc("/api/events/history", func(w http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(w).Encode([]historyEvent{{
			Metadata: map[string]string{
				"clip.t1": "2026-01-01T12:00:00Z",
				"clip.t2": "2026-01-01T12:01:15Z",
			},
		}})
	})
	mux.HandleFunc("/clips/get", func(w http.ResponseWriter, r *http.Request) {
		if got := r.URL.Query().Get("duration"); got != "5.000" {
			t.Errorf("duration = %q, want 5.000", got)
		}
		w.Header().Set("Content-Type", "video/mp4")
		_, _ = w.Write(make([]byte, 70*1024))
	})
	mux.HandleFunc("/webrtc/api/ws", func(w http.ResponseWriter, r *http.Request) {
		conn, err := websocket.Accept(w, r, nil)
		if err != nil {
			t.Errorf("accept websocket: %v", err)
			return
		}
		defer conn.CloseNow()
		ctx, cancel := context.WithTimeout(r.Context(), time.Second)
		defer cancel()
		_, offer, err := conn.Read(ctx)
		if err != nil {
			t.Errorf("read offer: %v", err)
			return
		}
		if !strings.Contains(string(offer), `"type":"mse"`) {
			t.Errorf("unexpected offer: %s", offer)
		}
		_ = conn.Write(ctx, websocket.MessageText, []byte(`{"type":"mse","value":"video/mp4"}`))
		_ = conn.Write(ctx, websocket.MessageBinary, make([]byte, 70*1024))
	})

	server := httptest.NewServer(mux)
	defer server.Close()

	if err := checkClip(context.Background(), server.URL, time.Second); err != nil {
		t.Fatalf("checkClip: %v", err)
	}
	if err := checkMSE(context.Background(), server.URL, time.Second); err != nil {
		t.Fatalf("checkMSE: %v", err)
	}
}

func TestClipSmokeRejectsNonVideoResponse(t *testing.T) {
	mux := http.NewServeMux()
	mux.HandleFunc("/api/events/history", func(w http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(w).Encode([]historyEvent{{
			Metadata: map[string]string{
				"clip.t1": "2026-01-01T12:00:00Z",
				"clip.t2": "2026-01-01T12:01:15Z",
			},
		}})
	})
	mux.HandleFunc("/clips/get", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "text/html")
		_, _ = w.Write(make([]byte, 70*1024))
	})
	server := httptest.NewServer(mux)
	defer server.Close()

	if err := checkClip(context.Background(), server.URL, time.Second); err == nil {
		t.Fatal("expected non-video content type to fail")
	}
}

func TestClipSmokeRejectsRedirectAwayFromProxy(t *testing.T) {
	media := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "video/mp4")
		_, _ = w.Write(make([]byte, 70*1024))
	}))
	defer media.Close()

	mux := http.NewServeMux()
	mux.HandleFunc("/api/events/history", func(w http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(w).Encode([]historyEvent{{
			Metadata: map[string]string{
				"clip.t1": "2026-01-01T12:00:00Z",
				"clip.t2": "2026-01-01T12:01:15Z",
			},
		}})
	})
	mux.HandleFunc("/clips/get", func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, media.URL+"/bypassed.mp4", http.StatusTemporaryRedirect)
	})
	proxy := httptest.NewServer(mux)
	defer proxy.Close()

	if err := checkClip(context.Background(), proxy.URL, time.Second); err == nil {
		t.Fatal("expected redirect away from proxy to fail")
	}
}
