// accesslog.go — one structured line per request on the phone API and clips.
//
// The iPhone app downloads clips and reads events through /api/v1/*; without
// a server-side record a failed clip leaves no trace anywhere. ACCESS_LOG
// selects what is logged at INFO:
//
//	api (default)  /api/v1/*, /clips/* and /zones/*
//	all            every request
//	off            nothing
//
// Only the path and the names of query parameters are logged, never their
// values or any header that can carry a credential.
package main

import (
	"bufio"
	"errors"
	"log/slog"
	"net"
	"net/http"
	"sort"
	"strings"
	"time"
)

const (
	accessLogAPI = "api"
	accessLogAll = "all"
	accessLogOff = "off"
)

func accessLogMode(v string) string {
	switch strings.ToLower(strings.TrimSpace(v)) {
	case accessLogAll:
		return accessLogAll
	case accessLogOff:
		return accessLogOff
	default:
		return accessLogAPI
	}
}

func accessLogged(mode, path string) bool {
	switch mode {
	case accessLogAll:
		return true
	case accessLogOff:
		return false
	}
	return strings.HasPrefix(path, "/api/v1/") || path == "/api/v1" ||
		strings.HasPrefix(path, "/clips/") || strings.HasPrefix(path, "/zones/")
}

// accessLogMiddleware logs completed requests. Streaming responses (SSE,
// WebSocket upgrades) are logged when they end, with their full duration.
func accessLogMiddleware(mode string, next http.Handler) http.Handler {
	if mode == accessLogOff {
		return next
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !accessLogged(mode, r.URL.Path) {
			next.ServeHTTP(w, r)
			return
		}
		start := time.Now()
		aw := &accessResponseWriter{ResponseWriter: w}
		next.ServeHTTP(aw, r)
		status := aw.status
		if status == 0 {
			status = http.StatusOK
		}
		if aw.hijacked {
			status = http.StatusSwitchingProtocols
		}
		attrs := []any{
			"method", r.Method,
			"path", r.URL.Path,
			"status", status,
			"bytes", aw.bytes,
			"dur_ms", time.Since(start).Milliseconds(),
			"client", clientAddr(r),
		}
		if keys := queryKeys(r); keys != "" {
			attrs = append(attrs, "query_keys", keys)
		}
		if rg := r.Header.Get("Range"); rg != "" {
			attrs = append(attrs, "range", rg)
		}
		if ua := r.UserAgent(); ua != "" {
			if len(ua) > 120 {
				ua = ua[:120]
			}
			attrs = append(attrs, "ua", ua)
		}
		if aw.writeErr != nil {
			attrs = append(attrs, "write_err", aw.writeErr.Error())
		}
		if status >= 500 {
			slog.Warn("access", attrs...)
			return
		}
		slog.Info("access", attrs...)
	})
}

func clientAddr(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		host = r.RemoteAddr
	}
	// A reverse proxy in front of the dashboard forwards the original
	// client; record it next to the hop that reached us.
	if fwd := strings.TrimSpace(strings.Split(r.Header.Get("X-Forwarded-For"), ",")[0]); fwd != "" {
		return fwd + " via " + host
	}
	return host
}

func queryKeys(r *http.Request) string {
	q := r.URL.Query()
	if len(q) == 0 {
		return ""
	}
	keys := make([]string, 0, len(q))
	for k := range q {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return strings.Join(keys, ",")
}

// accessResponseWriter records status, bytes and the first write error while
// keeping the Flusher and Hijacker interfaces the SSE and WebSocket handlers
// assert on.
type accessResponseWriter struct {
	http.ResponseWriter
	status   int
	bytes    int64
	writeErr error
	hijacked bool
}

func (a *accessResponseWriter) WriteHeader(code int) {
	if a.status == 0 {
		a.status = code
	}
	a.ResponseWriter.WriteHeader(code)
}

func (a *accessResponseWriter) Write(b []byte) (int, error) {
	if a.status == 0 {
		a.status = http.StatusOK
	}
	n, err := a.ResponseWriter.Write(b)
	a.bytes += int64(n)
	if err != nil && a.writeErr == nil {
		a.writeErr = err
	}
	return n, err
}

func (a *accessResponseWriter) Flush() {
	if f, ok := a.ResponseWriter.(http.Flusher); ok {
		f.Flush()
	}
}

func (a *accessResponseWriter) Hijack() (net.Conn, *bufio.ReadWriter, error) {
	h, ok := a.ResponseWriter.(http.Hijacker)
	if !ok {
		return nil, nil, errors.New("hijack not supported")
	}
	conn, rw, err := h.Hijack()
	if err == nil {
		a.hijacked = true
	}
	return conn, rw, err
}

// Unwrap lets http.ResponseController reach the underlying writer.
func (a *accessResponseWriter) Unwrap() http.ResponseWriter { return a.ResponseWriter }
