// client_diagnostics.go — client-reported failure notes, logged and never stored.
//
// When a clip download or the AVPlayer fails on the phone, the app
// posts one bounded JSON diagnostic here (fire-and-forget, at most one attempt).
// The proxy has no server-side record of *why* a clip failed — the access log
// only shows a 200 download — so this is the cheapest way to see the client's
// own reason next to it. Responses carry no data: the handler validates,
// rate-limits, writes one WARN line, and returns 204.
package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/http"
	"sync"
	"time"
)

const (
	clientDiagnosticsSchema        = "swift-edge-vision.client-diagnostic/v1"
	clientDiagnosticsMaxBody       = 4 << 10 // 4 KiB
	clientDiagnosticsMaxPerMinute  = 30
	clientDiagnosticsMaxEventKey   = 256
	clientDiagnosticsMaxReason     = 64
	clientDiagnosticsMaxDetail     = 512
	clientDiagnosticsMaxAppVersion = 32
)

type clientDiagnostic struct {
	Schema     string `json:"schema"`
	Kind       string `json:"kind"`
	EventKey   string `json:"event_key"`
	Reason     string `json:"reason"`
	Detail     string `json:"detail"`
	AppVersion string `json:"app_version"`
}

type clientDiagnosticsAPI struct {
	mu   sync.Mutex
	sent map[string][]time.Time
	now  func() time.Time
}

func newClientDiagnosticsAPI(now func() time.Time) *clientDiagnosticsAPI {
	return &clientDiagnosticsAPI{sent: make(map[string][]time.Time), now: now}
}

func (a *clientDiagnosticsAPI) serve(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	if !a.allow(clientDiagnosticIP(r)) {
		writeMobileError(w, http.StatusTooManyRequests, "rate_limited", true, "client diagnostic rate limit exceeded")
		return
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, clientDiagnosticsMaxBody))
	if err != nil {
		var tooLarge *http.MaxBytesError
		if errors.As(err, &tooLarge) {
			writeMobileError(w, http.StatusRequestEntityTooLarge, "validation_failed", false, "client diagnostic body exceeds 4 KiB")
		} else {
			writeMobileError(w, http.StatusBadRequest, "validation_failed", false, "client diagnostic body could not be read")
		}
		return
	}
	var diagnostic clientDiagnostic
	decoder := json.NewDecoder(bytes.NewReader(body))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&diagnostic); err != nil {
		writeMobileError(w, http.StatusBadRequest, "validation_failed", false, "client diagnostic body is not valid JSON")
		return
	}
	if err := ensureJSONEOF(decoder); err != nil {
		writeMobileError(w, http.StatusBadRequest, "validation_failed", false, "client diagnostic body must contain exactly one JSON object")
		return
	}
	if err := validateClientDiagnostic(diagnostic); err != nil {
		writeMobileError(w, http.StatusBadRequest, "validation_failed", false, err.Error())
		return
	}
	slog.Warn(
		"client_diagnostic",
		"kind", diagnostic.Kind,
		"event_key", diagnostic.EventKey,
		"reason", diagnostic.Reason,
		"detail", diagnostic.Detail,
		"app_version", diagnostic.AppVersion,
		"client", clientAddr(r),
	)
	w.WriteHeader(http.StatusNoContent)
}

func validateClientDiagnostic(diagnostic clientDiagnostic) error {
	if diagnostic.Schema != clientDiagnosticsSchema {
		return fmt.Errorf("unsupported client diagnostic schema")
	}
	if !member(diagnostic.Kind, "clip_failed", "player_failed") {
		return fmt.Errorf("unsupported client diagnostic kind")
	}
	for _, bound := range []struct {
		name    string
		value   string
		maximum int
	}{
		{"event_key", diagnostic.EventKey, clientDiagnosticsMaxEventKey},
		{"reason", diagnostic.Reason, clientDiagnosticsMaxReason},
		{"detail", diagnostic.Detail, clientDiagnosticsMaxDetail},
		{"app_version", diagnostic.AppVersion, clientDiagnosticsMaxAppVersion},
	} {
		if len(bound.value) > bound.maximum {
			return fmt.Errorf("%s exceeds %d bytes", bound.name, bound.maximum)
		}
	}
	return nil
}

// allow keeps a per-client-IP sliding one-minute window of accepted posts.
// State is in-memory only; nothing about a diagnostic is persisted.
func (a *clientDiagnosticsAPI) allow(ip string) bool {
	now := a.now()
	cutoff := now.Add(-time.Minute)
	a.mu.Lock()
	defer a.mu.Unlock()
	recent := a.sent[ip][:0]
	for _, at := range a.sent[ip] {
		if at.After(cutoff) {
			recent = append(recent, at)
		}
	}
	if len(recent) >= clientDiagnosticsMaxPerMinute {
		a.sent[ip] = recent
		return false
	}
	a.sent[ip] = append(recent, now)
	if len(a.sent) > 1024 { // opportunistic prune of expired clients
		for ip, stamps := range a.sent {
			if len(stamps) == 0 {
				delete(a.sent, ip)
			}
		}
	}
	return true
}

// clientDiagnosticIP is the identity the rate limit keys on: the direct
// peer. X-Forwarded-For is client-controlled and never used for this.
func clientDiagnosticIP(r *http.Request) string {
	if host, _, err := net.SplitHostPort(r.RemoteAddr); err == nil {
		return host
	}
	return r.RemoteAddr
}
