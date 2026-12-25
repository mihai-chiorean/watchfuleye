// native_live.go — the iPhone app's native WebRTC routes.
//
// This build offers native live video in one mode, "direct": the phone and
// go2rtc exchange media straight across the LAN, with no TURN relay. It is off
// until LIVE_CANDIDATE_HOST names the host's private IPv4 address. Off, both
// routes answer a typed 503 (native_live_unavailable, Cache-Control:
// no-store) and the bootstrap reports native_live as "disabled".
//
// In direct mode (which requires AUTH_MODE=token):
//
//   - POST /api/v1/live/whep accepts only an offer to receive one video
//     stream (sdp_guard.go: go2rtc would otherwise take the client as a
//     producer of the camera stream), removes the offer's ICE candidates so
//     go2rtc probes no address a client chose, and forwards it to go2rtc's
//     WHEP endpoint for the one stream (src=camera). go2rtc's answer reaches
//     the phone with every ICE candidate removed except the exactly-formed
//     configured host candidate (LIVE_CANDIDATE_HOST:LIVE_WEBRTC_PORT, typ
//     host) and with its c=/o= addresses set to 0.0.0.0. A go2rtc that is
//     misconfigured, or that learned a public address through STUN, can
//     therefore never hand the phone an address outside the LAN.
//   - GET /api/v1/live/turn-credentials still answers the typed 503: there is
//     no relay. App builds that only know the relay mode read native_live as
//     ready, ask for credentials, get that 503 and stop, as they do today.
//
// The browser dashboard's live view (MSE over /webrtc/api/ws) does not use
// these routes. The contract the app implements is in README.md, "Native live
// video".
package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/netip"
	"net/url"
	"regexp"
	"strconv"
	"time"
)

const (
	nativeLiveModeDirect = "direct"

	// defaultLiveMediaPort is go2rtc's WebRTC port, inside the container and,
	// unless LIVE_WEBRTC_PORT says otherwise, on the host.
	defaultLiveMediaPort = 8555

	// nativeWHEPMaxSDPBytes bounds the answer read from go2rtc (the offer is
	// bounded by maxViewerOfferBytes).
	nativeWHEPMaxSDPBytes = 1 << 20

	// nativeWHEPUpstreamTimeout bounds one exchange with go2rtc, which answers
	// only after its ICE gathering completes.
	nativeWHEPUpstreamTimeout = 15 * time.Second

	// nativeWHEPMaxInFlight bounds concurrent signalling exchanges. Each one
	// makes go2rtc build a peer connection; one household needs few.
	nativeWHEPMaxInFlight = 4

	streamEpochHeader = "X-SEV-Stream-Epoch"
)

var streamEpochRE = regexp.MustCompile(`^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$`)

// nativeLiveCapability is the bootstrap's native_live entry. enabled and
// status keep the meaning every other capability has; mode, media_host and
// media_port are present only when native live is ready.
type nativeLiveCapability struct {
	Enabled   bool   `json:"enabled"`
	Status    string `json:"status"`
	Mode      string `json:"mode,omitempty"`
	MediaHost string `json:"media_host,omitempty"`
	MediaPort int    `json:"media_port,omitempty"`
}

type nativeLiveAPI struct {
	mediaHost   netip.Addr // invalid ⇒ native live is off
	mediaPort   int
	upstreamURL string
	setAuth     func(http.Header)
	client      *http.Client
	slots       chan struct{}
}

func newNativeLiveAPI(cfg config) *nativeLiveAPI {
	api := &nativeLiveAPI{
		mediaPort:   cfg.liveMediaPort,
		upstreamURL: cfg.webrtcBase + "/api/webrtc?" + url.Values{"src": {defaultStreamName}}.Encode(),
		setAuth:     cfg.setGo2RTCAuth,
		client:      &http.Client{Timeout: nativeWHEPUpstreamTimeout, CheckRedirect: noUpstreamRedirects},
		slots:       make(chan struct{}, nativeWHEPMaxInFlight),
	}
	if cfg.liveCandidateHost != "" {
		// Validate has already accepted it; an unparsable value leaves the
		// feature off rather than half on.
		if addr, err := parseLiveCandidateHost(cfg.liveCandidateHost); err == nil {
			api.mediaHost = addr
		}
	}
	return api
}

func (n *nativeLiveAPI) direct() bool { return n != nil && n.mediaHost.IsValid() }

func (n *nativeLiveAPI) capability() nativeLiveCapability {
	if !n.direct() {
		return nativeLiveCapability{Enabled: false, Status: "disabled"}
	}
	return nativeLiveCapability{
		Enabled:   true,
		Status:    "ready",
		Mode:      nativeLiveModeDirect,
		MediaHost: n.mediaHost.String(),
		MediaPort: n.mediaPort,
	}
}

// parseLiveCandidateHost accepts only a private IPv4 literal (10/8,
// 172.16/12, 192.168/16). A host name would need DNS on both go2rtc and the
// phone, and anything outside those ranges is not a LAN address.
func parseLiveCandidateHost(raw string) (netip.Addr, error) {
	addr, err := netip.ParseAddr(raw)
	if err != nil || !addr.Is4() || !addr.IsPrivate() {
		return netip.Addr{}, fmt.Errorf("LIVE_CANDIDATE_HOST must be a private IPv4 address (10.0.0.0/8, 172.16.0.0/12 or 192.168.0.0/16), got %q", raw)
	}
	return addr, nil
}

func (c config) validateNativeLive() error {
	if c.liveCandidateHost == "" {
		return nil
	}
	// The app sends neither Origin nor Sec-Fetch-Site, so in AUTH_MODE=none
	// the request guard would refuse every WHEP offer while the bootstrap
	// reported native live as ready. Refuse that combination outright.
	if c.authMode != authModeToken {
		return fmt.Errorf("LIVE_CANDIDATE_HOST requires AUTH_MODE=token: the iPhone app authenticates with DASHBOARD_TOKEN")
	}
	if _, err := parseLiveCandidateHost(c.liveCandidateHost); err != nil {
		return err
	}
	if c.liveMediaPortRaw != "" {
		if n, err := strconv.Atoi(c.liveMediaPortRaw); err != nil || n != c.liveMediaPort {
			return fmt.Errorf("invalid LIVE_WEBRTC_PORT %q", c.liveMediaPortRaw)
		}
	}
	if c.liveMediaPort < 1 || c.liveMediaPort > 65535 {
		return fmt.Errorf("LIVE_WEBRTC_PORT must be between 1 and 65535, got %d", c.liveMediaPort)
	}
	return nil
}

func nativeLiveNoStore(w http.ResponseWriter) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Pragma", "no-cache")
}

// serveTURNCredentials always answers the typed 503: this build has no relay.
func (n *nativeLiveAPI) serveTURNCredentials(w http.ResponseWriter, _ *http.Request) {
	nativeLiveNoStore(w)
	msg := "native live video needs a TURN relay, which this backend does not provide"
	if n.direct() {
		msg = "this backend serves native live video in direct mode, without a TURN relay; do not request TURN credentials"
	}
	writeMobileError(w, http.StatusServiceUnavailable, "native_live_unavailable", false, msg)
}

// serveWHEP is POST /api/v1/live/whep.
func (n *nativeLiveAPI) serveWHEP(w http.ResponseWriter, r *http.Request) {
	nativeLiveNoStore(w)
	if !n.direct() {
		writeMobileError(w, http.StatusServiceUnavailable, "native_live_unavailable", false,
			"native live video is not enabled on this backend")
		return
	}
	offer, status, msg := readViewerOffer(w, r)
	if status != 0 {
		writeMobileError(w, status, "validation_failed", false, msg)
		return
	}
	offer, strippedCandidates := stripOfferCandidates(offer)

	select {
	case n.slots <- struct{}{}:
		defer func() { <-n.slots }()
	default:
		writeMobileError(w, http.StatusServiceUnavailable, "live_busy", true, "too many live sessions are being set up; retry shortly")
		return
	}

	start := time.Now()
	answer, epoch, status, err := n.exchange(r.Context(), offer)
	if err != nil {
		var ue *nativeLiveUpstreamError
		if errors.As(err, &ue) {
			slog.Warn("native live: WHEP exchange failed", "code", ue.code, "upstream_status", status,
				"dur_ms", time.Since(start).Milliseconds(), "err", ue.detail)
			writeMobileError(w, http.StatusBadGateway, ue.code, ue.retryable, ue.message)
			return
		}
		// Client went away or the request context ended.
		slog.Info("native live: WHEP exchange cancelled", "err", err)
		writeMobileError(w, http.StatusBadGateway, "upstream_unavailable", true, "live video signalling did not complete")
		return
	}
	filtered, kept, dropped := filterDirectAnswer(answer, n.mediaHost, n.mediaPort)
	if kept == 0 {
		slog.Warn("native live: go2rtc answer has no candidate for the configured host; check LIVE_CANDIDATE_HOST and the go2rtc live config",
			"media_host", n.mediaHost.String(), "media_port", n.mediaPort, "dropped_candidates", dropped)
		writeMobileError(w, http.StatusBadGateway, "invalid_upstream_response", false,
			"the relay offered no LAN media address; the backend's live settings are incomplete")
		return
	}
	slog.Info("native live: WHEP answer sent", "kept_candidates", kept, "dropped_candidates", dropped,
		"stripped_offer_candidates", strippedCandidates,
		"dur_ms", time.Since(start).Milliseconds())
	w.Header().Set("Content-Type", "application/sdp")
	w.Header().Set("Content-Length", strconv.Itoa(len(filtered)))
	if epoch != "" {
		w.Header().Set(streamEpochHeader, epoch)
	}
	w.WriteHeader(http.StatusCreated)
	_, _ = w.Write(filtered)
}

type nativeLiveUpstreamError struct {
	code      string
	retryable bool
	message   string // for the client
	detail    string // for the log
}

func (e *nativeLiveUpstreamError) Error() string { return e.code + ": " + e.detail }

// exchange posts the offer to go2rtc and returns its answer and, when go2rtc
// sent a well-formed one, the stream epoch. Only the offer, Content-Type,
// Accept and go2rtc's own credentials go upstream: the app's token and every
// other request header stay here.
func (n *nativeLiveAPI) exchange(ctx context.Context, offer []byte) (answer []byte, epoch string, status int, err error) {
	ctx, cancel := context.WithTimeout(ctx, nativeWHEPUpstreamTimeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, n.upstreamURL, bytes.NewReader(offer))
	if err != nil {
		return nil, "", 0, &nativeLiveUpstreamError{"upstream_unavailable", true, "live video signalling is unavailable", err.Error()}
	}
	req.Header.Set("Content-Type", "application/sdp")
	req.Header.Set("Accept", "application/sdp")
	n.setAuth(req.Header)
	resp, err := n.client.Do(req)
	if err != nil {
		if ctx.Err() != nil && !errors.Is(ctx.Err(), context.DeadlineExceeded) {
			return nil, "", 0, ctx.Err()
		}
		// *url.Error embeds the URL; it holds no credential (those travel in
		// the Authorization header only), so it is safe to log.
		return nil, "", 0, &nativeLiveUpstreamError{"upstream_unavailable", true, "live video signalling is unavailable", err.Error()}
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, nativeWHEPMaxSDPBytes+1))
	if err != nil {
		return nil, "", resp.StatusCode, &nativeLiveUpstreamError{"upstream_unavailable", true, "live video signalling is unavailable", err.Error()}
	}
	if resp.StatusCode != http.StatusCreated {
		return nil, "", resp.StatusCode, &nativeLiveUpstreamError{"upstream_rejected", true,
			"the relay refused the live session; the camera may be offline",
			fmt.Sprintf("go2rtc answered %d", resp.StatusCode)}
	}
	if len(body) > nativeWHEPMaxSDPBytes || !looksLikeSDP(body) {
		return nil, "", resp.StatusCode, &nativeLiveUpstreamError{"invalid_upstream_response", false,
			"the relay returned an invalid answer", "answer is not SDP or exceeds 1 MiB"}
	}
	if v := resp.Header.Get(streamEpochHeader); streamEpochRE.MatchString(v) {
		epoch = v
	}
	return body, epoch, resp.StatusCode, nil
}
