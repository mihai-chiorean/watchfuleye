// go2rtc.go — the /webrtc/* allowlist in front of go2rtc's HTTP API (:1984).
//
// go2rtc's API is not safe to expose wholesale: /api/streams and /api/config
// return the camera RTSP URL including its credentials, /api/config can rewrite
// the config, /api/exit and /api/restart stop the relay, and api/webrtc or
// api/ws with a dst/src URL can publish to or dial arbitrary sources. The BFF
// therefore forwards only the live-video endpoints the dashboard (monitor.html)
// and the iOS app use, rebuilds the upstream query from the one parameter each
// endpoint needs, and injects the go2rtc API credentials itself.
package main

import (
	"encoding/base64"
	"errors"
	"net/http"
	"net/url"
	"regexp"
	"slices"
	"strings"
)

// go2rtcRoute is one allowlisted go2rtc endpoint.
type go2rtcRoute struct {
	methods   []string
	websocket bool              // the request must be a WebSocket upgrade
	param     string            // the only query parameter forwarded upstream
	valid     func(string) bool // validates the single value of param
}

var (
	readMethods = []string{http.MethodGet, http.MethodHead}

	// HLS session ids are go2rtc core.RandString(8, 62) values; allow some
	// headroom but never anything outside [A-Za-z0-9].
	hlsSessionIDRE = regexp.MustCompile(`^[A-Za-z0-9]{1,64}$`)
)

// isLiveSource limits the stream a viewer may request to the relay's one
// stream (src=camera, see deploy/go2rtc/go2rtc.yaml). Anything else — notably
// a URL — could make go2rtc dial an arbitrary source.
func isLiveSource(v string) bool { return v == defaultStreamName }

func isHLSSessionID(v string) bool { return hlsSessionIDRE.MatchString(v) }

// go2rtcRoutes maps the go2rtc API path (after the /webrtc prefix) to its
// policy. Every entry is called by a client in this repo:
//
//	/api/ws            monitor.html MSE live view (WebSocket)
//	/api/webrtc        monitor.html #live=webrtc WHEP offer
//	/api/stream.m3u8   the iPhone app's HLS live view
//	/api/hls/*         the relative playlist/segment URLs stream.m3u8 returns
var go2rtcRoutes = map[string]go2rtcRoute{
	"/api/ws":                {methods: []string{http.MethodGet}, websocket: true, param: "src", valid: isLiveSource},
	"/api/webrtc":            {methods: []string{http.MethodPost}, param: "src", valid: isLiveSource},
	"/api/stream.m3u8":       {methods: readMethods, param: "src", valid: isLiveSource},
	"/api/hls/playlist.m3u8": {methods: readMethods, param: "id", valid: isHLSSessionID},
	"/api/hls/segment.ts":    {methods: readMethods, param: "id", valid: isHLSSessionID},
	"/api/hls/init.mp4":      {methods: readMethods, param: "id", valid: isHLSSessionID},
	"/api/hls/segment.m4s":   {methods: readMethods, param: "id", valid: isHLSSessionID},
}

// resolveGo2RTC checks r against the allowlist. On success it returns the
// upstream path and the rebuilt query (only the route's parameter, so dst=,
// access_token= and any other parameter never reach go2rtc). On failure it
// returns the HTTP status to answer with and leaves the route zero.
func resolveGo2RTC(r *http.Request) (upPath, rawQuery string, route go2rtcRoute, status int) {
	upPath = strings.TrimPrefix(r.URL.Path, "/webrtc")
	route, ok := go2rtcRoutes[upPath]
	// Reject encoded path tricks: the escaped form must equal the decoded one.
	if !ok || r.URL.EscapedPath() != r.URL.Path {
		return "", "", go2rtcRoute{}, http.StatusNotFound
	}
	if !slices.Contains(route.methods, r.Method) {
		return "", "", go2rtcRoute{}, http.StatusMethodNotAllowed
	}
	if route.websocket != isWSUpgrade(r) {
		return "", "", go2rtcRoute{}, http.StatusBadRequest
	}
	q, err := url.ParseQuery(r.URL.RawQuery)
	if err != nil {
		return "", "", go2rtcRoute{}, http.StatusBadRequest
	}
	vals := q[route.param]
	if len(vals) != 1 || !route.valid(vals[0]) {
		return "", "", go2rtcRoute{}, http.StatusBadRequest
	}
	return upPath, url.Values{route.param: vals}.Encode(), route, http.StatusOK
}

// go2rtcUsernameRE/go2rtcPasswordRE are the character sets accepted for
// go2rtc's API credentials; anything else is rejected at startup rather than
// sent in a header.
var (
	go2rtcUsernameRE = regexp.MustCompile(`^[A-Za-z0-9._-]{1,64}$`)
	go2rtcPasswordRE = regexp.MustCompile(`^[A-Za-z0-9._~-]{16,128}$`)
)

// validateGo2RTCCredentials accepts both empty (go2rtc API auth not yet
// enabled) or a well-formed pair. Error messages never include the values.
func validateGo2RTCCredentials(username, password string) error {
	if username == "" && password == "" {
		return nil
	}
	if !go2rtcUsernameRE.MatchString(username) || !go2rtcPasswordRE.MatchString(password) {
		return errors.New("GO2RTC_API_USERNAME and GO2RTC_API_PASSWORD must be set together: username 1-64 of [A-Za-z0-9._-], password 16-128 of [A-Za-z0-9._~-]")
	}
	return nil
}

// go2rtcAuthorization is the Authorization header value the BFF presents to
// go2rtc, or "" when no go2rtc API credentials are configured. The credentials
// travel only in this header — never in a URL — so no upstream URL the BFF logs
// or returns in an error can carry them.
func (c config) go2rtcAuthorization() string {
	if c.go2rtcAPIUsername == "" {
		return ""
	}
	return "Basic " + base64.StdEncoding.EncodeToString([]byte(c.go2rtcAPIUsername+":"+c.go2rtcAPIPassword))
}

// setGo2RTCAuth replaces any Authorization on an outbound go2rtc request with
// the BFF's own credentials (or removes it when none are configured).
func (c config) setGo2RTCAuth(h http.Header) {
	h.Del("Authorization")
	if a := c.go2rtcAuthorization(); a != "" {
		h.Set("Authorization", a)
	}
}
