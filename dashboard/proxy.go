// proxy.go — per-route handler implementations.
//
// Route classes:
//   - Static file serving (monitor.html and its scripts)
//   - Detector REST proxy  (/detector/* → detector :9090/*)
//   - Live video           (/webrtc/<allowlisted go2rtc paths> → go2rtc :1984, see go2rtc.go)
//   - Zones file endpoints (/zones/baseline.jpg, /zones/spec.json)
//
// WebSocket upgrades and SSE/MJPEG streaming are delegated to ws.go and stream.go.
package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"math"
	"mime"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

var sha256RE = regexp.MustCompile(`^[0-9A-Fa-f]{64}$`)

// proxy groups all handler state.
type proxy struct {
	cfg config

	// corsOrigins is the exact-match Origin allowlist (from CORS_ORIGINS).
	// Empty => no cross-origin requests are echoed (same-origin only).
	corsOrigins map[string]struct{}

	// httputil.ReverseProxy instances for each upstream — used for plain
	// REST routes only. Stream and WS routes bypass these.
	detectorProxy  *httputil.ReverseProxy
	webrtcProxy    *httputil.ReverseProxy
	zoneUpdater    zoneDeviceUpdater
	zoneMu         sync.Mutex
	mqttBridge     *mqttBridge
	mobileEvents   *mobileEventsAPI
	mobileFeedback *mobileFeedbackAPI
	nativeLive     *nativeLiveAPI

	clientDiagnostics *clientDiagnosticsAPI
	now               func() time.Time
}

func newProxy(cfg config) *proxy {
	return newProxyWithContext(context.Background(), cfg)
}

func newProxyWithContext(ctx context.Context, cfg config) *proxy {
	p := &proxy{
		cfg:          cfg,
		corsOrigins:  make(map[string]struct{}, len(cfg.corsOrigins)),
		zoneUpdater:  newLiveZoneUpdater(cfg),
		mobileEvents: newMobileEventsAPI(cfg.mobileEventsEnabled, cfg.mobileEventsSourceURL, cfg.mobileEventsSourceToken),
		now:          time.Now,
	}
	p.clientDiagnostics = newClientDiagnosticsAPI(p.now)
	p.nativeLive = newNativeLiveAPI(cfg)
	p.mobileFeedback = newMobileFeedbackAPI(cfg.mobileFeedbackEnabled, cfg.mobileFeedbackDBPath, time.Now)
	p.mobileEvents.feedback = p.mobileFeedback
	p.mobileEvents.configureClips(
		cfg.mobileEventClipsEnabled,
		cfg.clipPlaybackBase,
		cfg.notifierPinnedBase,
		cfg.mobileEventClipPath,
	)
	if p.mobileFeedback != nil && ctx.Done() != nil {
		go func() {
			<-ctx.Done()
			p.mobileFeedback.close()
		}()
	}
	if cfg.effectiveMQTTBridgeMode() != mqttBridgeOff {
		p.mqttBridge = newMQTTBridge(cfg)
		go p.mqttBridge.run(ctx)
	}
	for _, o := range cfg.corsOrigins {
		p.corsOrigins[o] = struct{}{}
	}

	detURL, _ := url.Parse(cfg.detectorBase)
	wrtcURL, _ := url.Parse(cfg.webrtcBase)

	// Each proxy strips its path prefix so the upstream sees the correct path.
	// /detector/foo → detector:9090/foo
	// /webrtc/foo   → go2rtc:1984/foo (only allowlisted foo; see go2rtc.go)
	p.detectorProxy = p.newPrefixStrippingProxy(detURL, "/detector")
	p.webrtcProxy = p.newGo2RTCProxy(wrtcURL)

	return p
}

// newPrefixStrippingProxy builds an httputil.ReverseProxy that:
//   - strips stripPrefix from the incoming path before forwarding
//   - sets the upstream scheme and host from target
//   - adds CORS headers to every response
//   - forwards WHEP-specific headers (ETag, ID, Location, Accept-Patch, Link)
//   - flushes immediately after each write (FlushInterval=-1)
func (p *proxy) newPrefixStrippingProxy(target *url.URL, stripPrefix string) *httputil.ReverseProxy {
	rp := &httputil.ReverseProxy{
		Rewrite: func(pr *httputil.ProxyRequest) {
			// Strip the mount-point prefix, leaving just the upstream-relative path.
			pr.Out.URL.Scheme = target.Scheme
			pr.Out.URL.Host = target.Host
			pr.Out.Host = target.Host
			upPath := strings.TrimPrefix(pr.In.URL.Path, stripPrefix)
			if upPath == "" {
				upPath = "/"
			}
			pr.Out.URL.Path = upPath
			pr.Out.URL.RawPath = ""
			// Strip the auth credential before forwarding upstream: the
			// dashboard token (Authorization header, and the access_token query
			// param used for SSE/WS) must not reach — or be logged by — the
			// device services, which never consume it.
			pr.Out.Header.Del("Authorization")
			q := pr.In.URL.Query()
			q.Del("access_token")
			pr.Out.URL.RawQuery = q.Encode()
			// Forward WHEP trickle-ICE header.
			if v := pr.In.Header.Get("If-Match"); v != "" {
				pr.Out.Header.Set("If-Match", v)
			}
		},
		ModifyResponse: func(resp *http.Response) error {
			// resp.Request is the OUTBOUND request; its Header carries the
			// client's Origin (Go copies request headers downstream).
			origin := ""
			if resp.Request != nil {
				origin = resp.Request.Header.Get("Origin")
			}
			p.applyCORS(resp.Header, origin)
			// Preserve WHEP-specific response headers.
			for _, hdr := range []string{"ETag", "ID", "Location", "Accept-Patch", "Link"} {
				if v := resp.Header.Get(hdr); v != "" {
					resp.Header.Set(hdr, v)
				}
			}
			return nil
		},
		ErrorHandler: func(w http.ResponseWriter, r *http.Request, err error) {
			slog.Warn("upstream error", "url", r.URL.String(), "err", err)
			p.applyCORS(w.Header(), r.Header.Get("Origin"))
			http.Error(w, "upstream unavailable", http.StatusBadGateway)
		},
		// Negative value: flush immediately after each write. This makes
		// ReverseProxy suitable for SSE and MJPEG responses as well.
		// For finite responses the cost is negligible.
		FlushInterval: -1,
	}
	return rp
}

// newGo2RTCProxy is the prefix-stripping proxy for go2rtc with the BFF's own
// go2rtc API credentials injected. The viewer's cookies never reach go2rtc, and
// a go2rtc 401 (BFF credentials missing or wrong) is reported as 502 without
// go2rtc's Basic challenge, so neither the browser's password prompt nor the
// dashboard's sign-in flow is triggered by an upstream misconfiguration.
func (p *proxy) newGo2RTCProxy(target *url.URL) *httputil.ReverseProxy {
	rp := p.newPrefixStrippingProxy(target, "/webrtc")
	rewrite, modify := rp.Rewrite, rp.ModifyResponse
	rp.Rewrite = func(pr *httputil.ProxyRequest) {
		rewrite(pr)
		pr.Out.Header.Del("Cookie")
		p.cfg.setGo2RTCAuth(pr.Out.Header)
	}
	rp.ModifyResponse = func(resp *http.Response) error {
		resp.Header.Del("Www-Authenticate")
		if resp.StatusCode == http.StatusUnauthorized {
			slog.Warn("go2rtc rejected the proxy's API credentials; check GO2RTC_API_USERNAME/GO2RTC_API_PASSWORD",
				"path", resp.Request.URL.Path, "credentials_configured", p.cfg.go2rtcAPIUsername != "")
			resp.StatusCode = http.StatusBadGateway
			resp.Status = "502 Bad Gateway"
		}
		return modify(resp)
	}
	return rp
}

// applyCORS writes CORS response headers, echoing the request Origin ONLY when
// it is in the configured allowlist. It never emits "*".
//
// When the Origin is absent (same-origin / non-browser) or not allowlisted, no
// Access-Control-Allow-Origin is written, so the browser blocks the cross-origin
// read. The method/header/expose hints are always safe to advertise.
func (p *proxy) applyCORS(h http.Header, origin string) {
	writeCORSHeaders(h, origin, p.corsOrigins)
}

// writeCORSHeaders is applyCORS without a proxy, shared with the auth
// middleware's preflight answer.
func writeCORSHeaders(h http.Header, origin string, allowed map[string]struct{}) {
	if origin != "" {
		if _, ok := allowed[origin]; ok {
			h.Set("Access-Control-Allow-Origin", origin)
			// Vary so caches don't serve one origin's ACAO to another.
			h.Add("Vary", "Origin")
			h.Set("Access-Control-Allow-Credentials", "true")
		}
	}
	h.Set("Access-Control-Allow-Methods", "GET, HEAD, POST, PUT")
	h.Set("Access-Control-Allow-Headers", "Authorization, Content-Type, If-Match")
	h.Set("Access-Control-Expose-Headers", "ETag, ID, Accept-Patch, Link, Location, X-Device-Update, X-Snapshot-Source, X-Snapshot-Mtime")
}

func corsOriginSet(origins []string) map[string]struct{} {
	set := make(map[string]struct{}, len(origins))
	for _, o := range origins {
		set[o] = struct{}{}
	}
	return set
}

// ─────────────────────────────────────────────────────────────────────────────
// Static file serving
// ─────────────────────────────────────────────────────────────────────────────

func (p *proxy) serveStatic(w http.ResponseWriter, r *http.Request) {
	path := r.URL.Path
	if path == "/" || path == "" {
		path = "/monitor.html"
	}
	// Sanitise: no directory traversal above staticRoot. The prefix check must
	// require a path separator after staticRoot (or exact match) — otherwise a
	// sibling dir whose name starts with staticRoot's (e.g. "<root>-extra")
	// would pass HasPrefix.
	clean := filepath.Clean(filepath.Join(p.cfg.staticRoot, filepath.FromSlash(path)))
	if clean != p.cfg.staticRoot && !strings.HasPrefix(clean, p.cfg.staticRoot+string(os.PathSeparator)) {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}

	fi, err := os.Stat(clean)
	if err != nil || fi.IsDir() {
		http.NotFound(w, r)
		return
	}

	f, err := os.Open(clean)
	if err != nil {
		http.NotFound(w, r)
		return
	}
	defer f.Close()

	// Determine content-type by extension.
	ext := strings.ToLower(filepath.Ext(clean))
	ctype := mime.TypeByExtension(ext)
	if ctype == "" {
		switch ext {
		case ".html", ".htm":
			ctype = "text/html; charset=utf-8"
		case ".js":
			ctype = "application/javascript"
		case ".css":
			ctype = "text/css"
		case ".json":
			ctype = "application/json"
		case ".md":
			ctype = "text/markdown; charset=utf-8"
		default:
			ctype = "application/octet-stream"
		}
	}

	w.Header().Set("Content-Type", ctype)
	w.Header().Set("Content-Length", strconv.FormatInt(fi.Size(), 10))
	w.Header().Set("Cache-Control", "no-cache")
	w.WriteHeader(http.StatusOK)
	io.Copy(w, f) //nolint:errcheck
}

// ─────────────────────────────────────────────────────────────────────────────
// Detector proxy  (/detector/* → detector :9090/*)
// ─────────────────────────────────────────────────────────────────────────────

// detectorPostPaths are the only detector routes a client may POST to through
// the dashboard. Everything else under /detector/ is read-only.
var detectorPostPaths = map[string]bool{"/api/zones/registration/sample": true}

func (p *proxy) serveDetector(w http.ResponseWriter, r *http.Request) {
	upPath := strings.TrimPrefix(r.URL.Path, "/detector")
	if hasControlChar(r.URL.Path) {
		http.Error(w, "bad request path", http.StatusBadRequest)
		return
	}
	switch {
	case r.Method == http.MethodGet || r.Method == http.MethodHead:
	case r.Method == http.MethodPost && detectorPostPaths[upPath]:
	default:
		w.Header().Set("Allow", "GET, HEAD")
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	// Intercept WebSocket upgrades (MSE-over-WS, /detector/detections).
	if isWSUpgrade(r) {
		wsPath := "/" + strings.TrimPrefix(r.URL.EscapedPath(), "/detector/")
		if q := withoutAccessToken(r.URL.RawQuery); q != "" {
			wsPath += "?" + q
		}
		tunnelWebSocket(w, r, p.cfg.detectorHost, p.cfg.detectorWSPort, wsPath, "")
		return
	}

	// Intercept SSE and MJPEG streams to ensure immediate flush.
	// Check the path — we know /api/detections/stream is SSE,
	// /stream is MJPEG. For other paths we let ReverseProxy handle.
	if r.Method == http.MethodGet && upPath == "/api/detections/stream" || strings.HasSuffix(upPath, "/stream") {
		if upPath == "/api/detections/stream" && p.cfg.mqttBridgeMode == mqttBridgeServe && p.mqttBridge != nil {
			p.applyCORS(w.Header(), r.Header.Get("Origin"))
			p.mqttBridge.serveSSE(w, r, p.cfg.maxSSEConsumers)
			return
		}
		upURL := p.cfg.detectorBase + strings.TrimPrefix(r.URL.EscapedPath(), "/detector")
		if q := withoutAccessToken(r.URL.RawQuery); q != "" {
			upURL += "?" + q
		}
		p.forwardStream(w, r, upURL, p.cfg.maxSSEConsumers)
		return
	}

	p.detectorProxy.ServeHTTP(w, r)
}

func (p *proxy) serveDetectionsTransport(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	if p.mqttBridge == nil {
		_ = json.NewEncoder(w).Encode(map[string]any{"mode": mqttBridgeOff, "connected": false, "ready": false})
		return
	}
	_ = json.NewEncoder(w).Encode(p.mqttBridge.diagnostics())
}

// ─────────────────────────────────────────────────────────────────────────────
// Events SSE proxy  (/api/events/stream → notifier NOTIFIER_EVENTS_URL)
//
// The notifier serves its dwell-state events as server-sent events. We forward
// them with the same immediate-flush, per-client-cancel semantics as the
// detector overlay stream.
// ─────────────────────────────────────────────────────────────────────────────

func (p *proxy) serveEventsStream(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	upURL := p.cfg.notifierEventsURL
	if q := withoutAccessToken(r.URL.RawQuery); q != "" {
		upURL += "?" + q
	}
	p.forwardStream(w, r, upURL, p.cfg.maxSSEConsumers)
}

// serveEventsHistory proxies GET /api/events/history?since=&limit= to the
// notifier's durable-history REST endpoint on the same listener as the
// SSE stream. Unlike serveEventsStream this is a finite JSON response, so it
// uses the one-shot proxySimple path rather than the streaming forwarder.
func (p *proxy) serveEventsHistory(w http.ResponseWriter, r *http.Request) {
	upURL := p.cfg.notifierHistoryURL
	if q := withoutAccessToken(r.URL.RawQuery); q != "" {
		upURL += "?" + q
	}
	p.proxySimple(w, r, upURL)
}

// serveMotorcycleObservation exposes the notifier's bounded operational view
// of the legacy/candidate lanes. It contains no raw tracker boxes or secrets.
func (p *proxy) serveMotorcycleObservation(w http.ResponseWriter, r *http.Request) {
	p.proxySimple(w, r, p.cfg.notifierObservationURL)
}

// redactQuery strips the query string from a URL for logging, replacing it with
// a "?<redacted>" marker when present. The snooze token (and any future query
// secret) must never reach the logs.
func redactQuery(rawURL string) string {
	if i := strings.IndexByte(rawURL, '?'); i >= 0 {
		return rawURL[:i] + "?<redacted>"
	}
	return rawURL
}

// sanitizeUpstreamErr returns err.Error() with the token-bearing upstream URL
// replaced by its query-redacted form. net/http's *url.Error embeds the full
// request URL (query included) in its string, so a raw err.Error() would leak
// ?token= into logs and the client response. We swap the exact URL substring for
// its redacted form; when the query cannot be located the whole error is
// dropped in favour of a generic message rather than risk a leak.
func sanitizeUpstreamErr(err error, upURL string) string {
	if err == nil {
		return ""
	}
	s := err.Error()
	if !strings.Contains(upURL, "?") {
		return s // no query ⇒ nothing to leak
	}
	redacted := redactQuery(upURL)
	if strings.Contains(s, upURL) {
		return strings.ReplaceAll(s, upURL, redacted)
	}
	// The error did not contain the exact URL (unexpected form); fail safe by not
	// echoing it at all.
	return "upstream request failed"
}

// serveSnooze is the DASHBOARD-facing snooze API, mounted behind the auth
// middleware (see buildMux):
//
//	GET  /api/snooze              → notifierSnoozeURL          (state)
//	POST /api/snooze[?duration=]  → notifierSnoozeURL          (arm)
//	POST /api/snooze/clear        → notifierSnoozeURL + "/clear" (clear)
//
// The notifier token is INJECTED SERVER-SIDE (p.cfg.snoozeToken); any client-
// supplied token is stripped so the dashboard JS never holds the secret. With
// AUTH_MODE=token the caller must present the dashboard token; with
// AUTH_MODE=none any client the network allowlist admits can snooze alerts.
// The unauthenticated ntfy-button path is serveSnoozeAction, gated separately.
func (p *proxy) serveSnooze(w http.ResponseWriter, r *http.Request) {
	upURL := p.cfg.notifierSnoozeURL
	switch {
	case r.URL.Path == "/api/snooze" && (r.Method == http.MethodGet || r.Method == http.MethodPost):
		// upURL as-is.
	case r.URL.Path == "/api/snooze/clear" && r.Method == http.MethodPost:
		upURL += "/clear"
	default:
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	p.forwardSnooze(w, r, upURL, r.URL.Query().Get("duration"))
}

// serveSnoozeAction is the UNAUTHENTICATED ntfy-button route:
//
//	POST /api/snooze/action?ticket=<signed>[&duration=]  → notifier arm
//
// The phone's ntfy push carries no dashboard token, so this route can't sit
// behind the auth middleware, and its URL travels through an ntfy topic. Instead of a
// reusable capability it requires a short-lived HMAC-signed TICKET minted by the
// notifier per push (verifySnoozeTicket: constant-time MAC + expiry). It is
// ARM-ONLY (never clear) and forwards to the notifier's arm endpoint with the
// notifier token injected server-side. Disabled (404) when no action secret is
// configured, so an unconfigured deploy has no blind-open surface.
func (p *proxy) serveSnoozeAction(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost || r.URL.Path != "/api/snooze/action" {
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	if p.cfg.snoozeActionSecret == "" {
		// No action secret configured ⇒ the route does not exist.
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	if !verifySnoozeTicket(p.cfg.snoozeActionSecret, r.URL.Query().Get("ticket"), time.Now()) {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}
	// Arm only — the button never clears.
	p.forwardSnooze(w, r, p.cfg.notifierSnoozeURL, r.URL.Query().Get("duration"))
}

// forwardSnooze rebuilds a minimal, safe query (duration only) + injects the
// notifier token server-side, then proxies to upURL. Shared by the
// authenticated dashboard route and the capability-gated action route so the notifier
// token injection lives in exactly one place.
func (p *proxy) forwardSnooze(w http.ResponseWriter, r *http.Request, upURL, duration string) {
	q := url.Values{}
	if duration != "" {
		q.Set("duration", duration)
	}
	if p.cfg.snoozeToken != "" {
		q.Set("token", p.cfg.snoozeToken)
	}
	if enc := q.Encode(); enc != "" {
		upURL += "?" + enc
	}
	p.proxySimple(w, r, upURL)
}

// ─────────────────────────────────────────────────────────────────────────────
// Clip playback proxy  (/clips/* → recorder :9996/*)
//
// The recorder's (MediaMTX) playback API serves:
//   GET /get?path=camera&start=<RFC3339>&duration=<sec>  → an fMP4 clip
//   GET /list?path=camera                                 → recorded segments
//
// The dashboard's history rows play a range through /clips/get; the range is the
// source of truth (a pinned file is retention-only). We strip the /clips prefix
// and forward to :9996 via the one-shot proxySimple path (finite responses;
// Range headers are already forwarded by proxySimple for video seeking).
// ─────────────────────────────────────────────────────────────────────────────

// clipPathRE constrains the mediamtx recording path name to a safe token so a
// crafted ?path= can't traverse or inject.
var clipPathRE = regexp.MustCompile(`^[A-Za-z0-9_-]{1,64}$`)

// clipMaxDurationS caps a single playback request's span. A range is at most the
// alert episode + padding (tens of seconds); this ceiling rejects an accidental
// or hostile multi-hour range that would make mediamtx stitch a huge clip.
const clipMaxDurationS = 600 // 10 minutes

func (p *proxy) serveClips(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	// Only the two mediamtx playback endpoints are exposed. Anything else 404s.
	upPath := strings.TrimPrefix(r.URL.Path, "/clips")
	if upPath != "/get" && upPath != "/list" {
		http.NotFound(w, r)
		return
	}
	q := r.URL.Query()
	// Validate the required path token before dispatching upstream — a bad value
	// must fail here, not at mediamtx.
	if pth := q.Get("path"); pth == "" || !clipPathRE.MatchString(pth) {
		http.Error(w, "invalid or missing path", http.StatusBadRequest)
		return
	}
	// Validate + cap start/duration on /get so a range can't ask mediamtx for an
	// unbounded stitch. /list carries neither.
	if upPath == "/get" {
		if _, err := time.Parse(time.RFC3339, q.Get("start")); err != nil {
			http.Error(w, "invalid or missing start (want RFC3339)", http.StatusBadRequest)
			return
		}
		// Accept both bare seconds ("75" — what the dashboard and mediamtx use)
		// and Go duration syntax ("75s"). time.ParseDuration alone rejects the
		// bare form.
		rawDur := q.Get("duration")
		d, err := time.ParseDuration(rawDur)
		if err != nil {
			if secs, ferr := strconv.ParseFloat(rawDur, 64); ferr == nil {
				d = time.Duration(secs * float64(time.Second))
				err = nil
			}
		}
		if err != nil || d <= 0 {
			http.Error(w, "invalid or missing duration", http.StatusBadRequest)
			return
		}
		if d > clipMaxDurationS*time.Second {
			http.Error(w, "duration exceeds cap", http.StatusBadRequest)
			return
		}
		// Normalize to bare seconds for mediamtx (it does not accept Go units).
		q.Set("duration", strconv.FormatFloat(d.Seconds(), 'f', -1, 64))
	}
	// Strip the access_token before building the upstream URL: the auth
	// middleware already consumed it (this handler only runs post-auth), and it
	// must never reach — or be logged by — mediamtx.
	q.Del("access_token")

	upURL := p.cfg.clipPlaybackBase + upPath
	if enc := q.Encode(); enc != "" {
		upURL += "?" + enc
	}
	p.proxySimple(w, r, upURL)
}

// pinnedIDRE constrains the decoded event_id to safe characters before it is
// forwarded to the notifier. Event IDs are StreamID.Key()+suffix — alnum plus
// the '/', '#', '_', '-', '.', ':' separators the notifier emits. Notably it
// FORBIDS the ".." sequence and any path separator that could escape the
// notifier's events dir; the notifier re-sanitizes, but a bad id must fail here.
var pinnedIDRE = regexp.MustCompile(`^[A-Za-z0-9_./#:-]{1,256}$`)

// servePinnedClip proxies GET /clips/pinned/<event_id>.mp4 to the notifier's
// pinned-file endpoint (…/api/events/pinned/<event_id>) so the dashboard can
// play the retained faststart clip — full duration + instant seek —
// instead of the fragmented /clips/get stream. The <event_id> segment is
// URL-decoded, validated (no traversal), and re-encoded for the upstream path;
// the notifier owns the on-disk filename mapping and its own sanitization.
func (p *proxy) servePinnedClip(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	if p.cfg.notifierPinnedBase == "" {
		http.Error(w, "pinned clips not configured", http.StatusServiceUnavailable)
		return
	}
	// Path is /clips/pinned/<event_id>.mp4. Strip the fixed prefix and the .mp4
	// suffix, then percent-decode the id.
	rest := strings.TrimPrefix(r.URL.Path, "/clips/pinned/")
	if rest == r.URL.Path || rest == "" {
		http.NotFound(w, r)
		return
	}
	rest = strings.TrimSuffix(rest, ".mp4")
	id, err := url.PathUnescape(rest)
	if err != nil || id == "" {
		http.Error(w, "invalid pinned clip id", http.StatusBadRequest)
		return
	}
	// Reject traversal / control characters before dispatching upstream.
	if strings.Contains(id, "..") || !pinnedIDRE.MatchString(id) {
		http.Error(w, "invalid pinned clip id", http.StatusBadRequest)
		return
	}
	upURL := p.cfg.notifierPinnedBase + url.PathEscape(id)
	p.proxySimple(w, r, upURL)
}

// ─────────────────────────────────────────────────────────────────────────────
// Live video proxy  /webrtc/<allowlisted> → go2rtc :1984/<allowlisted>
// ─────────────────────────────────────────────────────────────────────────────

// serveWebRTC forwards only the go2rtc live-video endpoints in go2rtcRoutes;
// every other /webrtc/* request (api/streams, api/config, the web UI, ...) is
// answered here and never reaches go2rtc.
func (p *proxy) serveWebRTC(w http.ResponseWriter, r *http.Request) {
	upPath, rawQuery, route, status := resolveGo2RTC(r)
	if status != http.StatusOK {
		if status == http.StatusMethodNotAllowed {
			w.Header().Set("Allow", strings.Join(go2rtcRoutes[strings.TrimPrefix(r.URL.Path, "/webrtc")].methods, ", "))
		}
		http.Error(w, http.StatusText(status), status)
		return
	}
	if route.websocket {
		// MSE-over-WS at /webrtc/api/ws.
		tunnelWebSocket(w, r, p.cfg.go2rtcHost, p.cfg.webrtcWSPort, upPath+"?"+rawQuery, p.cfg.go2rtcAuthorization())
		return
	}
	out := r.Clone(r.Context())
	if upPath == "/api/webrtc" {
		// The same offer rules as the app's native route (sdp_guard.go): an
		// offer that sends video would make the viewer a producer of the
		// camera stream.
		offer, status, msg := readViewerOffer(w, r)
		if status != 0 {
			http.Error(w, msg, status)
			return
		}
		out.Body = io.NopCloser(bytes.NewReader(offer))
		out.ContentLength = int64(len(offer))
		out.Header.Set("Content-Type", "application/sdp")
	}
	out.URL.Path = "/webrtc" + upPath
	out.URL.RawPath = ""
	out.URL.RawQuery = rawQuery
	p.webrtcProxy.ServeHTTP(w, out)
}

// noUpstreamRedirects is the CheckRedirect of every upstream HTTP client: a
// 3xx from an upstream is returned as it is and never followed, so no upstream
// (or anything that can answer in its place) can point the backend at another
// host.
func noUpstreamRedirects(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }

// withoutAccessToken drops the viewer's access_token query parameter (the
// dashboard token used for SSE/WS) before a query is forwarded upstream.
func withoutAccessToken(rawQuery string) string {
	if rawQuery == "" {
		return ""
	}
	q, err := url.ParseQuery(rawQuery)
	if err != nil {
		return ""
	}
	q.Del("access_token")
	return q.Encode()
}

// ─────────────────────────────────────────────────────────────────────────────
// proxySimple: fire a one-shot upstream request and copy response.
// Used where we need more control than httputil.ReverseProxy's path rewriting.
// ─────────────────────────────────────────────────────────────────────────────

func (p *proxy) proxySimple(w http.ResponseWriter, r *http.Request, upURL string) {
	// Build upstream request.
	upReq, err := http.NewRequestWithContext(r.Context(), r.Method, upURL, r.Body)
	if err != nil {
		http.Error(w, "bad upstream URL", http.StatusInternalServerError)
		return
	}
	// Forward relevant headers — but NOT Authorization: the dashboard token
	// is for this proxy only and must not reach the upstreams (which don't
	// consume it and would log it).
	for _, hdr := range []string{"Content-Type", "If-Match", "Range"} {
		if v := r.Header.Get(hdr); v != "" {
			upReq.Header.Set(hdr, v)
		}
	}
	if r.ContentLength > 0 {
		upReq.ContentLength = r.ContentLength
	}

	client := &http.Client{Timeout: 30 * time.Second, CheckRedirect: noUpstreamRedirects}
	resp, err := client.Do(upReq)
	if err != nil {
		// The error from Do is a *url.Error whose string embeds the FULL request
		// URL (query and all), so both the log and the client-facing message must
		// have the token-bearing query redacted — this is an error path an
		// attacker could deliberately trigger to leak ?token= into logs/responses.
		safeErr := sanitizeUpstreamErr(err, upURL)
		slog.Warn("upstream request failed", "url", redactQuery(upURL), "err", safeErr)
		p.applyCORS(w.Header(), r.Header.Get("Origin"))
		http.Error(w, "upstream unavailable", http.StatusBadGateway)
		return
	}
	defer resp.Body.Close()

	// Copy response headers.
	h := w.Header()
	p.applyCORS(h, r.Header.Get("Origin"))
	// Content-Range is forwarded so a 206 Partial Content response drives
	// standards-compliant <video> seeking (the clip playback path). Without it a
	// browser range request gets bytes but no range header and cannot seek.
	for _, hdr := range []string{"Content-Type", "Content-Length", "Content-Range", "ETag", "ID", "Location", "Accept-Patch", "Link", "Accept-Ranges"} {
		if v := resp.Header.Get(hdr); v != "" {
			h.Set(hdr, v)
		}
	}
	w.WriteHeader(resp.StatusCode)
	io.Copy(w, resp.Body) //nolint:errcheck
}

// ─────────────────────────────────────────────────────────────────────────────
// Zones endpoints
// ─────────────────────────────────────────────────────────────────────────────

// serveZonesBaseline serves /zones/baseline.jpg.
// Refreshes the cached snapshot from go2rtc if older than 60 s. The alignment
// editor uses ?fresh=1 to force a current frame after a reported camera move.
func (p *proxy) serveZonesBaseline(w http.ResponseWriter, r *http.Request) {
	const maxAgeS = 60
	cached := filepath.Join(p.cfg.stateDir, "baseline-current.jpg")

	// Attempt refresh if stale.
	freshRequested := r.URL.Query().Get("fresh") == "1"
	needRefresh := freshRequested
	if fi, err := os.Stat(cached); err == nil {
		if !needRefresh && time.Since(fi.ModTime()) < time.Duration(maxAgeS)*time.Second {
			needRefresh = false
		} else if !needRefresh {
			needRefresh = true
		}
	} else {
		needRefresh = true
	}
	if needRefresh {
		if err := refreshBaseline(p.cfg, cached); err != nil && freshRequested {
			http.Error(w, "fresh baseline snapshot unavailable", http.StatusServiceUnavailable)
			return
		}
	}

	path := cached
	fi, err := os.Stat(path)
	if err != nil {
		http.Error(w, "no baseline snapshot available (go2rtc unreachable)", http.StatusNotFound)
		return
	}

	f, err := os.Open(path)
	if err != nil {
		http.Error(w, "cannot read snapshot", http.StatusInternalServerError)
		return
	}
	defer f.Close()

	h := w.Header()
	h.Set("Content-Type", "image/jpeg")
	h.Set("Content-Length", strconv.FormatInt(fi.Size(), 10))
	h.Set("Cache-Control", "no-cache")
	h.Set("X-Snapshot-Source", filepath.Base(path))
	h.Set("X-Snapshot-Mtime", strconv.FormatInt(fi.ModTime().Unix(), 10))
	p.applyCORS(h, r.Header.Get("Origin"))
	w.WriteHeader(http.StatusOK)
	io.Copy(w, f) //nolint:errcheck
}

// refreshBaseline fetches a JPEG frame from go2rtc and atomically saves it to
// cached path. Ordinary reads may ignore an error and serve the old cache; an
// explicit alignment request must surface the error instead.
func refreshBaseline(cfg config, cached string) error {
	upURL := cfg.webrtcBase + "/api/frame.jpeg?src=" + defaultStreamName
	req, err := http.NewRequest(http.MethodGet, upURL, nil)
	if err != nil {
		return err
	}
	cfg.setGo2RTCAuth(req.Header)
	client := &http.Client{Timeout: 6 * time.Second, CheckRedirect: noUpstreamRedirects}
	resp, err := client.Do(req)
	if err != nil {
		slog.Debug("zones baseline refresh: go2rtc unreachable", "err", err)
		return err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("go2rtc snapshot status %d", resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, 5*1024*1024))
	if err != nil {
		return err
	}
	// Validate JPEG magic bytes.
	if len(body) < 1024 || body[0] != 0xff || body[1] != 0xd8 || body[2] != 0xff {
		return errors.New("go2rtc snapshot is not a valid JPEG")
	}
	dir := filepath.Dir(cached)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, "baseline-*.tmp")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	if _, err := tmp.Write(body); err != nil {
		tmp.Close()
		os.Remove(tmpName)
		return err
	}
	if err := tmp.Close(); err != nil {
		os.Remove(tmpName)
		return err
	}
	if err := os.Rename(tmpName, cached); err != nil {
		os.Remove(tmpName)
		return err
	}
	return nil
}

// serveZonesSpecGet serves the zone file the detector and notifier load.
func (p *proxy) serveZonesSpecGet(w http.ResponseWriter, r *http.Request) {
	p.zoneMu.Lock()
	defer p.zoneMu.Unlock()
	body, ack, err := p.zoneUpdater.Current(r.Context(), p.cfg)
	if err != nil {
		http.Error(w, "zone spec unavailable: "+err.Error(), http.StatusServiceUnavailable)
		return
	}
	h := w.Header()
	h.Set("Content-Type", "application/json")
	h.Set("Content-Length", strconv.Itoa(len(body)))
	h.Set("Cache-Control", "no-cache")
	h.Set("ETag", zoneETag(ack))
	p.applyCORS(h, r.Header.Get("Origin"))
	w.WriteHeader(http.StatusOK)
	w.Write(body) //nolint:errcheck
}

// serveZonesSpecPut handles PUT /zones/spec.json.
// The submitted revision plus If-Match hash identify the editor's base. The
// zone file is read first and is then replaced with an atomic compare-and-swap.
func (p *proxy) serveZonesSpecPut(w http.ResponseWriter, r *http.Request) {
	p.zoneMu.Lock()
	defer p.zoneMu.Unlock()
	const maxBodyBytes = 1 << 20 // 1 MiB sanity cap
	raw, err := io.ReadAll(io.LimitReader(r.Body, maxBodyBytes))
	if err != nil {
		http.Error(w, "failed to read body", http.StatusBadRequest)
		return
	}
	// Parse and validate.
	var spec map[string]interface{}
	decoder := json.NewDecoder(bytes.NewReader(raw))
	decoder.UseNumber()
	if err := decoder.Decode(&spec); err != nil {
		http.Error(w, "invalid JSON: "+err.Error(), http.StatusBadRequest)
		return
	}
	if err := decoder.Decode(&struct{}{}); err != io.EOF {
		http.Error(w, "invalid JSON: trailing content", http.StatusBadRequest)
		return
	}

	for _, key := range []string{"schema", "revision", "version", "camera_id", "frame_size", "calibration", "zones", "calibration_landmarks"} {
		if _, ok := spec[key]; !ok {
			http.Error(w, "missing required key: "+key, http.StatusBadRequest)
			return
		}
	}
	if schema, _ := spec["schema"].(string); schema != zoneSpecSchema {
		http.Error(w, "unsupported schema", http.StatusBadRequest)
		return
	}
	version, versionOK := strictFloat(spec["version"])
	if !versionOK || version != 1 {
		http.Error(w, "unsupported version", http.StatusBadRequest)
		return
	}
	cameraID, ok := spec["camera_id"].(string)
	if !ok || cameraID == "" {
		http.Error(w, "camera_id must be a non-empty string", http.StatusBadRequest)
		return
	}
	if err := validateZoneSpecContract(raw); err != nil {
		http.Error(w, "invalid ZoneSpec: "+err.Error(), http.StatusBadRequest)
		return
	}

	// Validate frame_size.
	if err := validateFrameSize(spec["frame_size"]); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}

	// Validate zones.
	fw, fh := extractFrameDims(spec["frame_size"])
	if err := validateZones(spec["zones"], fw, fh); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	baseHash, err := parseZoneIfMatch(r.Header.Get("If-Match"))
	if err != nil {
		http.Error(w, err.Error(), http.StatusPreconditionRequired)
		return
	}

	// The file on disk, not the browser, assigns the next revision. A stale browser body or ETag is rejected before any file changes.
	_, current, err := p.zoneUpdater.Current(r.Context(), p.cfg)
	if err != nil {
		http.Error(w, "persistent ZoneSpec unavailable: "+err.Error(), http.StatusServiceUnavailable)
		return
	}
	submittedRevision, revisionOK := strictFloat(spec["revision"])
	if !revisionOK || submittedRevision != float64(current.Revision) ||
		baseHash != current.ContentSHA256 || current.Schema != zoneSpecSchema ||
		current.CameraID != cameraID {
		w.Header().Set("ETag", zoneETag(current))
		http.Error(w, "zone edit conflict: reload the current persistent revision", http.StatusConflict)
		return
	}
	spec["revision"] = current.Revision + 1
	prettyJSON, err := json.MarshalIndent(spec, "", "  ")
	if err != nil {
		http.Error(w, "failed to encode spec: "+err.Error(), http.StatusInternalServerError)
		return
	}
	prettyJSON = append(prettyJSON, '\n')
	digest := fmt.Sprintf("%x", sha256.Sum256(prettyJSON))
	expected := zoneAck{
		Schema: zoneSpecSchema, Revision: current.Revision + 1,
		ContentSHA256: digest, CameraID: cameraID,
	}
	deviceResult := p.zoneUpdater.Update(r.Context(), p.cfg, prettyJSON, current, expected)
	if deviceResult.Conflict {
		if _, latest, readErr := p.zoneUpdater.Current(r.Context(), p.cfg); readErr == nil {
			w.Header().Set("ETag", zoneETag(latest))
		}
		http.Error(w, "zone edit conflict: persistent revision changed during save", http.StatusConflict)
		return
	}
	if !deviceResult.PersistentFile {
		// 502 unless the store said otherwise.
		switch deviceResult.failStatus {
		case http.StatusBadRequest:
			http.Error(w, "invalid ZoneSpec: "+deviceResult.Error, http.StatusBadRequest)
		case http.StatusServiceUnavailable:
			http.Error(w, "persistent ZoneSpec update failed: "+deviceResult.Error, http.StatusServiceUnavailable)
		default:
			http.Error(w, "persistent ZoneSpec update failed: "+deviceResult.Error, http.StatusBadGateway)
		}
		return
	}
	localSaved := true
	deviceStatus := "partial"
	status := http.StatusMultiStatus
	if deviceResult.complete() {
		deviceStatus = "ok"
		status = http.StatusOK
	}

	h := w.Header()
	h.Set("Content-Type", "application/json")
	h.Set("X-Device-Update", deviceStatus)
	h.Set("ETag", zoneETag(expected))
	p.applyCORS(h, r.Header.Get("Origin"))
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(struct {
		LocalSaved bool               `json:"local_saved"`
		Device     deviceUpdateResult `json:"device"`
	}{LocalSaved: localSaved, Device: deviceResult})
}

func (p *proxy) serveZonesStatus(w http.ResponseWriter, r *http.Request) {
	_, expected, err := p.zoneUpdater.Current(r.Context(), p.cfg)
	if err != nil {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusServiceUnavailable)
		_ = json.NewEncoder(w).Encode(deviceUpdateResult{Error: err.Error()})
		return
	}
	result := p.zoneUpdater.Status(r.Context(), p.cfg, expected)
	w.Header().Set("Content-Type", "application/json")
	p.applyCORS(w.Header(), r.Header.Get("Origin"))
	_ = json.NewEncoder(w).Encode(result)
}

func zoneETag(ack zoneAck) string {
	return `"` + strings.ToLower(ack.ContentSHA256) + `"`
}

func parseZoneIfMatch(header string) (string, error) {
	header = strings.TrimSpace(header)
	if len(header) != 66 || header[0] != '"' || header[len(header)-1] != '"' {
		return "", fmt.Errorf("If-Match with the loaded ZoneSpec ETag is required")
	}
	hash := strings.ToLower(header[1 : len(header)-1])
	if !sha256RE.MatchString(hash) {
		return "", fmt.Errorf("If-Match must contain one strong ZoneSpec SHA-256 ETag")
	}
	return hash, nil
}

// validateFrameSize checks that frame_size is [width, height] with positive numbers.
func validateFrameSize(v interface{}) error {
	arr, ok := v.([]interface{})
	if !ok || len(arr) != 2 {
		return fmt.Errorf("frame_size must be [width, height]")
	}
	for _, n := range arr {
		value, ok := strictFloat(n)
		if !ok {
			return fmt.Errorf("frame_size values must be numbers")
		}
		if value <= 0 {
			return fmt.Errorf("frame_size values must be positive")
		}
	}
	return nil
}

func extractFrameDims(v interface{}) (fw, fh float64) {
	arr, _ := v.([]interface{})
	if len(arr) == 2 {
		fw, _ = strictFloat(arr[0])
		fh, _ = strictFloat(arr[1])
	}
	return
}

func toFloat(v interface{}) float64 {
	value, _ := strictFloat(v)
	return value
}

func strictFloat(v interface{}) (float64, bool) {
	var value float64
	switch n := v.(type) {
	case float64:
		value = n
	case int:
		value = float64(n)
	case json.Number:
		parsed, err := strconv.ParseFloat(string(n), 64)
		if err != nil {
			return 0, false
		}
		value = parsed
	default:
		return 0, false
	}
	return value, !math.IsNaN(value) && !math.IsInf(value, 0)
}

func validateZones(v interface{}, fw, fh float64) error {
	zones, ok := v.(map[string]interface{})
	if !ok {
		return fmt.Errorf("zones must be an object")
	}
	allowed := map[string]bool{
		"motorcycle_zone": true, "motorcycle_buffer_zone": true,
		"sidewalk_zone": true, "street_ignore_zone": true,
		"driveway_zone": true, "garage_threshold_zone": true,
		"bin_storage_zone": true, "curb_bin_zone": true,
		"package_drop_zone": true,
	}
	for name, zd := range zones {
		if !allowed[name] {
			return fmt.Errorf("unknown zone %q", name)
		}
		zoneData, ok := zd.(map[string]interface{})
		if !ok {
			return fmt.Errorf("zone %q must be an object", name)
		}
		rawPoly, _ := zoneData["polygon"]
		poly, ok := rawPoly.([]interface{})
		if !ok || len(poly) < 3 {
			return fmt.Errorf("zone %q polygon must have >= 3 vertices", name)
		}
		points := make([][2]float64, 0, len(poly))
		for _, pt := range poly {
			pair, ok := pt.([]interface{})
			if !ok || len(pair) != 2 {
				return fmt.Errorf("zone %q has malformed vertex", name)
			}
			x, xOK := strictFloat(pair[0])
			y, yOK := strictFloat(pair[1])
			if !xOK || !yOK {
				return fmt.Errorf("zone %q vertex coordinates must be finite numbers", name)
			}
			if x < 0 || x > fw || y < 0 || y > fh {
				return fmt.Errorf("zone %q has vertex out of range [%v, %v]", name, pair[0], pair[1])
			}
			points = append(points, [2]float64{x, y})
		}
		if err := validateProxyPolygon(name, points); err != nil {
			return err
		}
	}
	for _, required := range []string{"motorcycle_zone", "motorcycle_buffer_zone"} {
		if _, ok := zones[required]; !ok {
			return fmt.Errorf("missing required zone %q", required)
		}
	}
	return nil
}

const (
	minimumProxyZoneArea               = 1.0
	maximumTapSearchRadiusPx           = 32.0
	maximumCalibrationLandmarks        = 16
	maximumTemplateVariantsPerLandmark = 3
	maximumAggregateLandmarkMatchOps   = 8_000_000
)

func validateProxyPolygon(name string, polygon [][2]float64) error {
	distinct := make(map[[2]float64]struct{}, len(polygon))
	var twiceArea float64
	for i, point := range polygon {
		distinct[point] = struct{}{}
		next := polygon[(i+1)%len(polygon)]
		twiceArea += point[0]*next[1] - next[0]*point[1]
	}
	if len(distinct) < 3 || len(distinct) != len(polygon) {
		return fmt.Errorf("zone %q polygon vertices must be distinct", name)
	}
	area := math.Abs(twiceArea) / 2
	if math.IsNaN(area) || math.IsInf(area, 0) || area < minimumProxyZoneArea {
		return fmt.Errorf("zone %q polygon area must be at least one square pixel", name)
	}
	if proxyPolygonSelfIntersects(polygon) {
		return fmt.Errorf("zone %q polygon must not self-intersect", name)
	}
	return nil
}

func proxyPolygonSelfIntersects(polygon [][2]float64) bool {
	for i := range polygon {
		iNext := (i + 1) % len(polygon)
		for j := i + 1; j < len(polygon); j++ {
			jNext := (j + 1) % len(polygon)
			if iNext == j || jNext == i {
				continue
			}
			if proxyLineSegmentsIntersect(polygon[i], polygon[iNext], polygon[j], polygon[jNext]) {
				return true
			}
		}
	}
	return false
}

func proxyLineSegmentsIntersect(a, b, c, d [2]float64) bool {
	orientation := func(p, q, r [2]float64) float64 {
		return (q[0]-p[0])*(r[1]-p[1]) - (q[1]-p[1])*(r[0]-p[0])
	}
	onSegment := func(p, q, r [2]float64) bool {
		return q[0] >= math.Min(p[0], r[0]) && q[0] <= math.Max(p[0], r[0]) &&
			q[1] >= math.Min(p[1], r[1]) && q[1] <= math.Max(p[1], r[1])
	}
	const epsilon = 1e-9
	o1, o2 := orientation(a, b, c), orientation(a, b, d)
	o3, o4 := orientation(c, d, a), orientation(c, d, b)
	if ((o1 > epsilon && o2 < -epsilon) || (o1 < -epsilon && o2 > epsilon)) &&
		((o3 > epsilon && o4 < -epsilon) || (o3 < -epsilon && o4 > epsilon)) {
		return true
	}
	return (math.Abs(o1) <= epsilon && onSegment(a, c, b)) ||
		(math.Abs(o2) <= epsilon && onSegment(a, d, b)) ||
		(math.Abs(o3) <= epsilon && onSegment(c, a, d)) ||
		(math.Abs(o4) <= epsilon && onSegment(c, b, d))
}

type zoneSpecContract struct {
	Schema               string                     `json:"schema"`
	Revision             int                        `json:"revision"`
	Version              int                        `json:"version"`
	CameraID             string                     `json:"camera_id"`
	FrameSize            []int                      `json:"frame_size"`
	Calibration          zoneCalibrationContract    `json:"calibration"`
	CalibrationLandmarks []zoneLandmarkContract     `json:"calibration_landmarks"`
	Zones                map[string]json.RawMessage `json:"zones"`
}

type zoneCalibrationContract struct {
	ReferenceCapturedAt   string                         `json:"reference_captured_at"`
	ReferenceImageSHA256  string                         `json:"reference_image_sha256"`
	TapSize               []int                          `json:"tap_size"`
	MinConfidentLandmarks int                            `json:"min_confident_landmarks"`
	SmallTranslationMaxPx float64                        `json:"small_translation_max_px"`
	LargeTranslationPx    float64                        `json:"large_translation_px"`
	SustainSamples        int                            `json:"sustain_samples"`
	MaxRotationDegrees    float64                        `json:"max_rotation_degrees"`
	MaxScaleDelta         float64                        `json:"max_scale_delta"`
	AutomaticRecovery     *zoneAutomaticRecoveryContract `json:"automatic_recovery,omitempty"`
}

type zoneAutomaticRecoveryContract struct {
	Enabled               bool    `json:"enabled"`
	MinConfidentLandmarks int     `json:"min_confident_landmarks"`
	SustainSamples        int     `json:"sustain_samples"`
	MaxDisplacementPx     float64 `json:"max_displacement_px"`
	MaxRotationDegrees    float64 `json:"max_rotation_degrees"`
	MaxScaleDelta         float64 `json:"max_scale_delta"`
	MaxResidualPx         float64 `json:"max_residual_px"`
}

type zoneLandmarkContract struct {
	Name               string                        `json:"name"`
	Px                 []int                         `json:"px"`
	TemplateSize       []int                         `json:"template_size"`
	TemplateAnchor     []float64                     `json:"template_anchor"`
	TemplateGrayBase64 string                        `json:"template_gray_b64"`
	TemplateSHA256     string                        `json:"template_sha256"`
	NCCMin             float64                       `json:"ncc_min"`
	SearchRadiusPx     float64                       `json:"search_radius_px"`
	TemplateVariants   []zoneTemplateVariantContract `json:"template_variants,omitempty"`
}

type zoneTemplateVariantContract struct {
	ID                 string    `json:"id"`
	TemplateSize       []int     `json:"template_size"`
	TemplateAnchor     []float64 `json:"template_anchor"`
	TemplateGrayBase64 string    `json:"template_gray_b64"`
	TemplateSHA256     string    `json:"template_sha256"`
	NCCMin             float64   `json:"ncc_min"`
}

// validateZoneSpecContract mirrors the detector's load-time invariants. The
// proxy must not durably replace the operator's last-good local file with bytes
// that either runtime consumer will necessarily reject.
func validateZoneSpecContract(raw []byte) error {
	var spec zoneSpecContract
	if err := json.Unmarshal(raw, &spec); err != nil {
		return err
	}
	if spec.Schema != zoneSpecSchema || spec.Version != 1 || spec.Revision <= 0 {
		return fmt.Errorf("unsupported schema/version or non-positive revision")
	}
	if spec.CameraID == "" || len(spec.FrameSize) != 2 || spec.FrameSize[0] <= 0 || spec.FrameSize[1] <= 0 {
		return fmt.Errorf("camera_id and positive frame_size are required")
	}
	c := spec.Calibration
	if c.ReferenceCapturedAt == "" || !sha256RE.MatchString(c.ReferenceImageSHA256) {
		return fmt.Errorf("calibration reference metadata is invalid")
	}
	if len(c.TapSize) != 2 || c.TapSize[0] <= 0 || c.TapSize[1] <= 0 {
		return fmt.Errorf("calibration tap_size must be positive [width,height]")
	}
	if c.TapSize[0] > spec.FrameSize[0] || c.TapSize[1] > spec.FrameSize[1] {
		return fmt.Errorf("calibration tap_size must fit within frame_size")
	}
	frameAspect := float64(spec.FrameSize[0]) / float64(spec.FrameSize[1])
	tapAspect := float64(c.TapSize[0]) / float64(c.TapSize[1])
	aspectTolerance := math.Max(frameAspect, tapAspect) * 1e-9
	if !finiteAll(frameAspect, tapAspect) || math.Abs(frameAspect-tapAspect) > aspectTolerance {
		return fmt.Errorf("calibration tap_size aspect ratio must match frame_size")
	}
	if c.MinConfidentLandmarks < 3 || c.MinConfidentLandmarks > len(spec.CalibrationLandmarks) {
		return fmt.Errorf("min_confident_landmarks must be between 3 and landmark count")
	}
	if len(spec.CalibrationLandmarks) > maximumCalibrationLandmarks {
		return fmt.Errorf("calibration_landmarks exceeds maximum count %d", maximumCalibrationLandmarks)
	}
	frameDiagonal := math.Hypot(float64(spec.FrameSize[0]), float64(spec.FrameSize[1]))
	if !finiteAll(c.SmallTranslationMaxPx, c.LargeTranslationPx, c.MaxRotationDegrees, c.MaxScaleDelta) ||
		c.SmallTranslationMaxPx <= 0 || c.LargeTranslationPx <= c.SmallTranslationMaxPx ||
		c.LargeTranslationPx > frameDiagonal || c.SustainSamples <= 0 ||
		c.MaxRotationDegrees <= 0 || c.MaxRotationDegrees > 45 ||
		c.MaxScaleDelta <= 0 || c.MaxScaleDelta > 0.5 {
		return fmt.Errorf("displacement thresholds are invalid")
	}
	if recovery := c.AutomaticRecovery; recovery != nil {
		if recovery.MinConfidentLandmarks < c.MinConfidentLandmarks ||
			recovery.MinConfidentLandmarks > len(spec.CalibrationLandmarks) ||
			recovery.SustainSamples < 2 ||
			!finiteAll(recovery.MaxDisplacementPx, recovery.MaxRotationDegrees, recovery.MaxScaleDelta, recovery.MaxResidualPx) ||
			recovery.MaxDisplacementPx <= c.SmallTranslationMaxPx || recovery.MaxDisplacementPx > frameDiagonal ||
			recovery.MaxRotationDegrees < c.MaxRotationDegrees || recovery.MaxRotationDegrees > 15 ||
			recovery.MaxScaleDelta < c.MaxScaleDelta || recovery.MaxScaleDelta > 0.2 ||
			recovery.MaxResidualPx < c.SmallTranslationMaxPx/2 || recovery.MaxResidualPx > c.SmallTranslationMaxPx {
			return fmt.Errorf("automatic_recovery policy is invalid")
		}
	}

	names := make(map[string]struct{}, len(spec.CalibrationLandmarks))
	aggregateMatchWork := int64(0)
	for _, landmark := range spec.CalibrationLandmarks {
		if landmark.Name == "" {
			return fmt.Errorf("landmark name is required")
		}
		if _, duplicate := names[landmark.Name]; duplicate {
			return fmt.Errorf("duplicate landmark %q", landmark.Name)
		}
		names[landmark.Name] = struct{}{}
		if len(landmark.Px) != 2 || landmark.Px[0] < 0 || landmark.Px[0] > spec.FrameSize[0] ||
			landmark.Px[1] < 0 || landmark.Px[1] > spec.FrameSize[1] {
			return fmt.Errorf("landmark %q lies outside frame_size", landmark.Name)
		}
		if !finiteAll(landmark.SearchRadiusPx) ||
			landmark.SearchRadiusPx < c.SmallTranslationMaxPx {
			return fmt.Errorf("landmark %q has invalid template metadata", landmark.Name)
		}
		if recovery := c.AutomaticRecovery; recovery != nil && recovery.Enabled &&
			landmark.SearchRadiusPx < recovery.MaxDisplacementPx {
			return fmt.Errorf("landmark %q search_radius_px must cover automatic_recovery.max_displacement_px", landmark.Name)
		}
		scaledRadiusX := landmark.SearchRadiusPx * float64(c.TapSize[0]) / float64(spec.FrameSize[0])
		scaledRadiusY := landmark.SearchRadiusPx * float64(c.TapSize[1]) / float64(spec.FrameSize[1])
		if !finiteAll(scaledRadiusX, scaledRadiusY) ||
			scaledRadiusX > maximumTapSearchRadiusPx || scaledRadiusY > maximumTapSearchRadiusPx {
			return fmt.Errorf("landmark %q search_radius_px exceeds bounded tap search work", landmark.Name)
		}
		candidateWidth := int64(math.Ceil(scaledRadiusX))*2 + 1
		candidateHeight := int64(math.Ceil(scaledRadiusY))*2 + 1
		searchCandidates := candidateWidth * candidateHeight
		if err := validateZoneTemplate(
			landmark.Name,
			landmark.TemplateSize,
			landmark.TemplateAnchor,
			landmark.TemplateGrayBase64,
			landmark.TemplateSHA256,
			landmark.NCCMin,
			c.TapSize,
			searchCandidates,
			&aggregateMatchWork,
		); err != nil {
			return err
		}
		if len(landmark.TemplateVariants) > maximumTemplateVariantsPerLandmark {
			return fmt.Errorf(
				"landmark %q template_variants exceeds %d",
				landmark.Name,
				maximumTemplateVariantsPerLandmark,
			)
		}
		variantIDs := make(map[string]struct{}, len(landmark.TemplateVariants))
		for _, variant := range landmark.TemplateVariants {
			if variant.ID == "" || variant.ID == "primary" {
				return fmt.Errorf("landmark %q template variant id must be non-empty and not primary", landmark.Name)
			}
			if _, duplicate := variantIDs[variant.ID]; duplicate {
				return fmt.Errorf("landmark %q has duplicate template variant %q", landmark.Name, variant.ID)
			}
			variantIDs[variant.ID] = struct{}{}
			if err := validateZoneTemplate(
				fmt.Sprintf("%s[%s]", landmark.Name, variant.ID),
				variant.TemplateSize,
				variant.TemplateAnchor,
				variant.TemplateGrayBase64,
				variant.TemplateSHA256,
				variant.NCCMin,
				c.TapSize,
				searchCandidates,
				&aggregateMatchWork,
			); err != nil {
				return err
			}
		}
	}
	return nil
}

func validateZoneTemplate(
	label string,
	size []int,
	anchor []float64,
	grayBase64 string,
	expectedSHA256 string,
	nccMin float64,
	tapSize []int,
	searchCandidates int64,
	aggregateMatchWork *int64,
) error {
	if len(size) != 2 || size[0] <= 2 || size[1] <= 2 ||
		size[0] > tapSize[0] || size[1] > tapSize[1] ||
		len(anchor) != 2 || !finiteAll(nccMin) || nccMin <= 0 || nccMin > 1 {
		return fmt.Errorf("landmark %q has invalid template metadata", label)
	}
	if !finiteAll(anchor...) ||
		anchor[0] < 0 || anchor[0] >= float64(size[0]) ||
		anchor[1] < 0 || anchor[1] >= float64(size[1]) {
		return fmt.Errorf("landmark %q template_anchor is outside template_size", label)
	}
	maxInt := int(^uint(0) >> 1)
	if size[0] > maxInt/size[1] {
		return fmt.Errorf("landmark %q template_size is too large", label)
	}
	expectedPixels := size[0] * size[1]
	pixels, err := base64.StdEncoding.DecodeString(grayBase64)
	if err != nil || len(pixels) != expectedPixels {
		return fmt.Errorf("landmark %q template bytes do not match template_size", label)
	}
	var intensitySum float64
	for _, pixel := range pixels {
		intensitySum += float64(pixel)
	}
	mean := intensitySum / float64(len(pixels))
	var centeredEnergy float64
	for _, pixel := range pixels {
		centered := float64(pixel) - mean
		centeredEnergy += centered * centered
	}
	if centeredEnergy <= 1 {
		return fmt.Errorf("landmark %q template must have non-zero intensity variance", label)
	}
	actual := fmt.Sprintf("%x", sha256.Sum256(pixels))
	if actual != strings.ToLower(expectedSHA256) {
		return fmt.Errorf("landmark %q template sha256 mismatch", label)
	}
	if int64(expectedPixels) > int64(maximumAggregateLandmarkMatchOps)/searchCandidates {
		return fmt.Errorf("aggregate landmark match work exceeds %d", maximumAggregateLandmarkMatchOps)
	}
	templateWork := searchCandidates * int64(expectedPixels)
	if *aggregateMatchWork > int64(maximumAggregateLandmarkMatchOps)-templateWork {
		return fmt.Errorf("aggregate landmark match work exceeds %d", maximumAggregateLandmarkMatchOps)
	}
	*aggregateMatchWork += templateWork
	return nil
}

func finiteAll(values ...float64) bool {
	for _, value := range values {
		if math.IsNaN(value) || math.IsInf(value, 0) {
			return false
		}
	}
	return true
}

func zoneRevisionAt(path string) (int, error) {
	body, err := os.ReadFile(path)
	if err != nil {
		return 0, err
	}
	var doc struct {
		Revision int `json:"revision"`
	}
	if err := json.Unmarshal(body, &doc); err != nil {
		return 0, err
	}
	if doc.Revision <= 0 {
		return 0, fmt.Errorf("current revision must be positive")
	}
	return doc.Revision, nil
}

func writeSpecAtomic(path string, spec map[string]interface{}) error {
	pretty, err := json.MarshalIndent(spec, "", "  ")
	if err != nil {
		return err
	}
	return writeSpecBytesAtomic(path, append(pretty, '\n'))
}

func writeSpecBytesAtomic(path string, pretty []byte) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	// Backup existing.
	if _, err := os.Stat(path); err == nil {
		bakPath := path + ".bak"
		src, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		if err := writeFileAtomic(bakPath, src); err != nil {
			return err
		}
	}
	return writeFileAtomic(path, pretty)
}

func writeFileAtomic(path string, body []byte) error {
	dir := filepath.Dir(path)
	tmp, err := os.CreateTemp(dir, "spec-*.tmp")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	if _, err := tmp.Write(body); err != nil {
		tmp.Close()
		os.Remove(tmpName)
		return err
	}
	if err := tmp.Sync(); err != nil {
		tmp.Close()
		os.Remove(tmpName)
		return err
	}
	if err := tmp.Close(); err != nil {
		os.Remove(tmpName)
		return err
	}
	if err := os.Rename(tmpName, path); err != nil {
		return err
	}
	d, err := os.Open(dir)
	if err != nil {
		return err
	}
	defer d.Close()
	return d.Sync()
}
