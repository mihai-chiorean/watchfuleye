// stream.go — SSE + MJPEG incremental forwarding.
//
// The key invariant: every chunk received from the upstream must be
// flushed to the client immediately, so overlay frames are never held back
// in a buffer.
//
// In Go, ReverseProxy with FlushInterval=-1 handles this for the
// httputil path. forwardStream() is the explicit version used when we
// need to count SSE consumers or apply a per-stream context deadline.
package main

import (
	"io"
	"log/slog"
	"net/http"
	"sync/atomic"
	"time"
)

// forwardStream proxies upURL to w with immediate per-chunk flushing.
// It respects r.Context() cancellation so the goroutine terminates when
// the browser disconnects.
//
// maxConsumers limits concurrent SSE consumers globally; if the limit is
// exceeded the request is rejected with 503.
func (p *proxy) forwardStream(w http.ResponseWriter, r *http.Request, upURL string, maxConsumers int) {
	// Consume one slot from the global counter.
	if !sseSlotAcquire(maxConsumers) {
		http.Error(w, "too many streaming consumers", http.StatusServiceUnavailable)
		return
	}
	defer sseSlotRelease()

	// Assert http.Flusher; required for incremental delivery.
	flusher, ok := w.(http.Flusher)
	if !ok {
		http.Error(w, "streaming not supported by this transport", http.StatusInternalServerError)
		return
	}

	// Build upstream request using the client's context so it is cancelled
	// automatically when the browser disconnects.
	upReq, err := http.NewRequestWithContext(r.Context(), http.MethodGet, upURL, nil)
	if err != nil {
		http.Error(w, "bad upstream URL", http.StatusInternalServerError)
		return
	}
	// Propagate SSE Last-Event-ID for resumption.
	if v := r.Header.Get("Last-Event-Id"); v != "" {
		upReq.Header.Set("Last-Event-Id", v)
	}

	client := &http.Client{
		// No overall timeout — the stream is long-lived.
		// Individual read deadlines are handled by the context.
		Timeout:       0,
		CheckRedirect: noUpstreamRedirects,
		// Disable gzip to get raw SSE bytes.
		Transport: &http.Transport{
			DisableCompression:    true,
			ResponseHeaderTimeout: 10 * time.Second,
		},
	}
	resp, err := client.Do(upReq)
	if err != nil {
		slog.Warn("stream upstream error", "url", upURL, "err", err)
		http.Error(w, "upstream unavailable", http.StatusBadGateway)
		return
	}
	defer resp.Body.Close()

	// Copy upstream response headers that matter for streams.
	h := w.Header()
	p.applyCORS(h, r.Header.Get("Origin"))
	if ct := resp.Header.Get("Content-Type"); ct != "" {
		h.Set("Content-Type", ct)
	}
	h.Set("Cache-Control", "no-cache, no-store")
	h.Set("Connection", "close")
	// No Content-Length for streaming responses.
	w.WriteHeader(resp.StatusCode)
	// Flush the headers immediately so the client (EventSource) sees the 200 and
	// connects even before the first event arrives. Without this, a quiet upstream
	// (no events yet) leaves the read loop blocked and the client sees no headers.
	flusher.Flush()

	// Copy body chunk-by-chunk, flushing after each read.
	// A 4 KiB buffer is enough to capture a full SSE event in one read;
	// the key property is that we never accumulate a 64 KiB buffer like
	// Python's resp.read(65536) did.
	buf := make([]byte, 4096)
	for {
		n, err := resp.Body.Read(buf)
		if n > 0 {
			if _, werr := w.Write(buf[:n]); werr != nil {
				// Browser disconnected — clean exit.
				return
			}
			flusher.Flush()
		}
		if err != nil {
			if err != io.EOF {
				slog.Debug("stream ended", "url", upURL, "err", err)
			}
			return
		}
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// SSE consumer counter — bounded to prevent goroutine pile-up.
// ─────────────────────────────────────────────────────────────────────────────

var sseConsumerCount atomic.Int64

func sseSlotAcquire(max int) bool {
	for {
		cur := sseConsumerCount.Load()
		if int(cur) >= max {
			return false
		}
		if sseConsumerCount.CompareAndSwap(cur, cur+1) {
			return true
		}
	}
}

func sseSlotRelease() {
	sseConsumerCount.Add(-1)
}
