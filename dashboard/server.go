package main

import (
	"context"
	"log/slog"
	"net/http"
	"runtime/debug"
	"time"
)

// buildMux wires all routes onto a new ServeMux and returns it.
//
// Go 1.22's enhanced pattern routing panics when a method-qualified pattern
// (e.g. "GET /") and a non-method-qualified prefix pattern (e.g. "/detector/")
// overlap in a way where one is "more specific in path but less specific in
// method". To avoid this we register all routes WITHOUT method qualifiers and
// dispatch methods manually inside each handler — except for the exact-match
// routes where Go's router handles method checking naturally via the full
// "METHOD /path" form on non-overlapping patterns.
//
// Concretely: /detector/, /webrtc/, and / are all method-agnostic
// prefixes at the mux level; each handler rejects disallowed methods itself.
//
// Auth posture: every route that proxies upstream data or mutates state is
// wrapped with mw (the token middleware). The static UI shell (/) is served
// without auth so a browser can load the page and ask for the token; it
// carries no upstream data. In AUTH_MODE=none the middleware is a pass-through
// (only reachable on loopback or from TRUSTED_CLIENT_CIDRS, enforced by
// config.Validate at startup).
func buildMux(cfg config, mw *authMiddleware) http.Handler {
	return buildMuxWithContext(context.Background(), cfg, mw)
}

func buildMuxWithContext(ctx context.Context, cfg config, mw *authMiddleware) http.Handler {
	mux := http.NewServeMux()

	p := newProxyWithContext(ctx, cfg)

	// protect wraps a handler func with the auth middleware.
	protect := func(h http.HandlerFunc) http.Handler { return mw.Wrap(h) }

	// ------------------------------------------------------------------ //
	// Exact-match routes with explicit methods (no overlap risk)          //
	// ------------------------------------------------------------------ //
	mux.Handle("GET /zones/baseline.jpg", protect(p.serveZonesBaseline))
	mux.Handle("GET /zones/spec.json", protect(p.serveZonesSpecGet))
	mux.Handle("GET /zones/status", protect(p.serveZonesStatus))
	// PUT /zones/spec.json replaces the zone file the detector and notifier
	// load. This MUST be authenticated — it changes what alerts fire.
	mux.Handle("PUT /zones/spec.json", protect(p.serveZonesSpecPut))
	// Notifier event SSE.
	mux.Handle("GET /api/events/stream", protect(p.serveEventsStream))
	// Durable dwell-event history from the notifier (:9093 /api/events/history).
	mux.Handle("GET /api/events/history", protect(p.serveEventsHistory))
	// Typed mobile read model for the iPhone app. Event handlers fail closed
	// until the notifier's occurrence source is enabled; they never fall back
	// to the dashboard's history route.
	mux.Handle("GET /api/v1/bootstrap", protect(p.serveMobileBootstrap))
	mux.Handle("GET /api/v1/events", protect(p.mobileEvents.serveEvents))
	mux.Handle("GET /api/v1/events/{event_key}", protect(p.mobileEvents.serveEventDetail))
	mux.Handle("GET /api/v1/events/{event_key}/clip", protect(p.mobileEvents.serveEventClip))
	mux.Handle("PUT /api/v1/feedback/{operation_id}", protect(p.mobileFeedback.servePut))
	mux.Handle("GET /api/v1/inbox/dispositions", protect(p.mobileFeedback.serveInboxDispositionList))
	mux.Handle("PUT /api/v1/inbox/dispositions/{operation_id}", protect(p.mobileFeedback.serveInboxDispositionPut))
	// Client-reported failure diagnostics. The phone posts one bounded JSON note when a clip or the player fails; it is validated,
	// rate-limited, logged at WARN, and never stored.
	mux.Handle("POST /api/v1/client-diagnostics", protect(p.clientDiagnostics.serve))
	// Native WebRTC for the iPhone app (native_live.go). Off unless
	// LIVE_CANDIDATE_HOST is set; then WHEP is served in direct (LAN) mode.
	// There is never a TURN relay, so turn-credentials always answers a
	// typed 503.
	mux.Handle("GET /api/v1/live/turn-credentials", protect(p.nativeLive.serveTURNCredentials))
	mux.Handle("POST /api/v1/live/whep", protect(p.nativeLive.serveWHEP))
	mux.Handle("GET /api/detections/transport", protect(p.serveDetectionsTransport))
	// The detector's class names (labels.go).
	mux.Handle("GET /api/labels", protect(p.serveLabels))
	mux.Handle("GET /api/presence/motorcycle-observation", protect(p.serveMotorcycleObservation))
	// Ride-out snooze API → notifier /api/snooze*. Two auth postures:
	//   - Dashboard state/arm/clear (/api/snooze, /api/snooze/clear) are behind
	//     the auth middleware (protect). The proxy injects the notifier's
	//     SNOOZE_TOKEN server-side.
	//   - The push-notification button (/api/snooze/action) carries no
	//     dashboard token, so it is unauthenticated but needs a short-lived
	//     HMAC ticket signed with SNOOZE_ACTION_SECRET, and it is arm-only.
	// Registered without a method qualifier (each handler validates method) so the
	// routes don't trip a Go 1.22 pattern-overlap panic against method-qualified
	// routes.
	mux.Handle("/api/snooze", protect(p.serveSnooze))
	mux.Handle("/api/snooze/clear", protect(p.serveSnooze))
	mux.Handle("/api/snooze/action", http.HandlerFunc(p.serveSnoozeAction))
	// Clip playback: /clips/get + /clips/list → recorder (MediaMTX) :9996.
	// Registered as a prefix (no method qualifier) so the handler owns method
	// validation; it 404s anything but /get and /list.
	mux.Handle("/clips/", protect(p.serveClips))
	// Pinned clip files: /clips/pinned/<event_id>.mp4 → notifier
	// /api/events/pinned/<event_id>. More specific than /clips/, so Go 1.22's
	// router dispatches this first; it serves the retained faststart MP4 (full
	// duration + instant seek) the dashboard prefers over the streaming range.
	mux.Handle("/clips/pinned/", protect(p.servePinnedClip))
	// /whoami is PUBLIC (no auth) so the dashboard can tell whether it must
	// ask for the token before connecting to any data route:
	//   {"auth":"none"}  => connect without credentials.
	//   {"auth":"token"} => the browser must send DASHBOARD_TOKEN.
	// It exposes no upstream data — only the proxy's own auth posture.
	mux.Handle("GET /whoami", http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"auth":"` + mw.mode() + `"}` + "\n"))
	}))
	// /whoami/check is protected: 204 when the request carries an accepted
	// token (or auth is off), 401 otherwise. The sign-in form uses it to
	// test a token before storing it.
	mux.Handle("GET /whoami/check", protect(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		w.WriteHeader(http.StatusNoContent)
	}))

	// ------------------------------------------------------------------ //
	// Prefix proxy routes — registered without method qualifier so that   //
	// every method routes here. Method validation is in each handler.    //
	// ------------------------------------------------------------------ //

	// /detector/* → detector :9090/*  (GET, WS, SSE, MJPEG)
	mux.Handle("/detector/", protect(p.serveDetector))

	// /webrtc/*   → go2rtc :1984, live-video allowlist only (go2rtc.go);
	//               everything else under /webrtc/ is 404/405/400 here.
	mux.Handle("/webrtc/", protect(p.serveWebRTC))

	// ------------------------------------------------------------------ //
	// Static catch-all — registered last, no method qualifier, accepts    //
	// everything that didn't match a more specific route.                 //
	// Served WITHOUT auth (UI shell only; no upstream data).              //
	// Handler itself rejects non-GET with 405.                            //
	// ------------------------------------------------------------------ //
	mux.Handle("/", http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
			return
		}
		p.serveStatic(w, r)
	}))

	return mux
}

// recoverMiddleware wraps an http.Handler with panic recovery.
// It logs the stack trace and returns 500 to the client.
func recoverMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		defer func() {
			if rec := recover(); rec != nil {
				slog.Error(
					"handler panic",
					"panic", rec,
					"stack", string(debug.Stack()),
					"method", r.Method,
					"path", r.URL.Path,
				)
				// Only write 500 if headers haven't been sent yet.
				// There's no clean way to detect this, but http.ResponseWriter
				// buffers header writes; a 500 after headers is a no-op.
				http.Error(w, "internal server error", http.StatusInternalServerError)
			}
		}()
		next.ServeHTTP(w, r)
	})
}

// logMiddleware is a thin request logger used in tests.
func logMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		lrw := &loggingResponseWriter{ResponseWriter: w, code: http.StatusOK}
		next.ServeHTTP(lrw, r)
		slog.Debug(
			"request",
			"method", r.Method,
			"path", r.URL.RequestURI(),
			"status", lrw.code,
			"dur_ms", time.Since(start).Milliseconds(),
		)
	})
}

type loggingResponseWriter struct {
	http.ResponseWriter
	code int
}

func (lrw *loggingResponseWriter) WriteHeader(code int) {
	lrw.code = code
	lrw.ResponseWriter.WriteHeader(code)
}
