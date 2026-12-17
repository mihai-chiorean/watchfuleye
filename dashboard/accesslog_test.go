package main

import (
	"bufio"
	"bytes"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func captureLog(t *testing.T) *bytes.Buffer {
	t.Helper()
	var buf bytes.Buffer
	prev := slog.Default()
	slog.SetDefault(slog.New(slog.NewTextHandler(&buf, &slog.HandlerOptions{Level: slog.LevelDebug})))
	t.Cleanup(func() { slog.SetDefault(prev) })
	return &buf
}

func TestAccessLogRecordsClipRequestsWithoutSecrets(t *testing.T) {
	buf := captureLog(t)
	h := accessLogMiddleware(accessLogAPI, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "video/mp4")
		_, _ = w.Write([]byte("0123456789"))
	}))
	req := httptest.NewRequest("GET", "/api/v1/events/abc/clip?token=SECRETVALUE&x=1", nil)
	req.Header.Set("Authorization", "Bearer SECRETVALUE")
	req.Header.Set("Range", "bytes=0-1")
	req.Header.Set("X-Forwarded-For", "198.51.100.7")
	req.Header.Set("User-Agent", "SEVLabeler/1 CFNetwork")
	h.ServeHTTP(httptest.NewRecorder(), req)
	out := buf.String()
	for _, want := range []string{"msg=access", "path=/api/v1/events/abc/clip", "status=200", "bytes=10",
		"query_keys=token,x", `range="bytes=0-1"`, `client="198.51.100.7 via 192.0.2.1"`, "CFNetwork"} {
		if !strings.Contains(out, want) {
			t.Errorf("log %q missing %q", out, want)
		}
	}
	if strings.Contains(out, "SECRETVALUE") {
		t.Fatalf("secret leaked into the access log: %s", out)
	}
}

func TestAccessLogScopeAndErrorLevel(t *testing.T) {
	buf := captureLog(t)
	fail := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Error(w, "upstream", http.StatusBadGateway)
	})
	accessLogMiddleware(accessLogAPI, fail).ServeHTTP(httptest.NewRecorder(), httptest.NewRequest("GET", "/metrics", nil))
	if buf.Len() != 0 {
		t.Fatalf("api mode logged a dashboard path: %s", buf.String())
	}
	accessLogMiddleware(accessLogAPI, fail).ServeHTTP(httptest.NewRecorder(), httptest.NewRequest("GET", "/api/v1/events", nil))
	if !strings.Contains(buf.String(), "level=WARN") || !strings.Contains(buf.String(), "status=502") {
		t.Fatalf("5xx not logged at WARN: %s", buf.String())
	}
	buf.Reset()
	accessLogMiddleware(accessLogMode("off"), fail).ServeHTTP(httptest.NewRecorder(), httptest.NewRequest("GET", "/api/v1/events", nil))
	if buf.Len() != 0 {
		t.Fatal("off mode logged")
	}
	accessLogMiddleware(accessLogMode("ALL"), fail).ServeHTTP(httptest.NewRecorder(), httptest.NewRequest("GET", "/metrics", nil))
	if !strings.Contains(buf.String(), "path=/metrics") {
		t.Fatal("all mode skipped a path")
	}
}

type hijackRecorder struct {
	*httptest.ResponseRecorder
	flushed bool
}

func (h *hijackRecorder) Flush() { h.flushed = true }
func (h *hijackRecorder) Hijack() (net.Conn, *bufio.ReadWriter, error) {
	c1, c2 := net.Pipe()
	_ = c2.Close()
	return c1, bufio.NewReadWriter(bufio.NewReader(c1), bufio.NewWriter(c1)), nil
}

func TestAccessLogKeepsFlusherAndHijacker(t *testing.T) {
	buf := captureLog(t)
	rec := &hijackRecorder{ResponseRecorder: httptest.NewRecorder()}
	h := accessLogMiddleware(accessLogAPI, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		f, ok := w.(http.Flusher)
		if !ok {
			t.Fatal("Flusher lost")
		}
		f.Flush()
		hj, ok := w.(http.Hijacker)
		if !ok {
			t.Fatal("Hijacker lost")
		}
		conn, _, err := hj.Hijack()
		if err != nil {
			t.Fatal(err)
		}
		_ = conn.Close()
	}))
	h.ServeHTTP(rec, httptest.NewRequest("GET", "/api/v1/live/ws", nil))
	if !rec.flushed || !strings.Contains(buf.String(), "status=101") {
		t.Fatalf("flushed=%v log=%s", rec.flushed, buf.String())
	}
}
