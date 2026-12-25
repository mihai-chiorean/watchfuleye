package main

import (
	"fmt"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"
)

// authMode selects the authentication posture.
type authMode string
type mqttBridgeMode string

const (
	authModeNone     authMode       = "none"  // no auth: loopback, or behind TRUSTED_CLIENT_CIDRS
	authModeToken    authMode       = "token" // shared bearer token on every protected route
	mqttBridgeOff    mqttBridgeMode = "off"
	mqttBridgeShadow mqttBridgeMode = "shadow"
	mqttBridgeServe  mqttBridgeMode = "serve"

	// Schema of the zone file shared by the detector and the notifier.
	zoneSpecSchema = "swift-edge-vision.zone-spec/v1"
	// Name of the go2rtc stream and the MediaMTX recording path in the
	// compose stack (deploy/go2rtc/go2rtc.yaml, deploy/mediamtx/mediamtx.yml).
	defaultStreamName = "camera"
)

// config holds all runtime configuration derived from environment variables.
type config struct {
	port       int    // listen port (LISTEN_PORT, default 8080)
	staticRoot string // directory containing monitor.html and its scripts
	// stateDir holds the dashboard's own files: the cached baseline frame and,
	// when enabled, the mobile feedback database.
	stateDir string
	// zoneSpecPath is the zone file the detector and the notifier load. The
	// dashboard edits it in place (compare-and-swap, see device.go) and then
	// asks both services to reload it. Empty disables zone editing.
	zoneSpecPath string

	// ---- Access control ----
	listenAddr         string   // bind host (LISTEN_ADDR); default 127.0.0.1
	authMode           authMode // AUTH_MODE ∈ {none, token}
	authToken          string   // DASHBOARD_TOKEN or the contents of DASHBOARD_TOKEN_FILE
	authTokenErr       string
	corsOrigins        []string // CORS_ORIGINS — exact-match allowlist; never "*"
	trustedClientCIDRs []string // TRUSTED_CLIENT_CIDRS — source networks allowed before route/auth handling
	// authNoneAllowNetworks (AUTH_NONE_ALLOW_NETWORKS=1) accepts AUTH_MODE=none
	// with an allowlist wider than loopback and single addresses.
	authNoneAllowNetworks bool
	// allowedHosts (ALLOWED_HOSTS) are extra Host names accepted in
	// AUTH_MODE=none, besides localhost and IP literals (request_guard.go).
	allowedHosts []string
	// labelsPath (LABELS_PATH) is the detector's label file, one class name
	// per line, served at /api/labels so the page names classes correctly.
	labelsPath string

	// Clip playback upstream: the recorder's (MediaMTX) playback API.
	// /clips/* is proxied here (GET /clips/get, GET /clips/list).
	clipPlaybackBase string

	// Notifier routes, all derived from NOTIFIER_URL.
	notifierEventsURL  string // event SSE
	notifierHistoryURL string // durable event history
	// Pinned-clip file base. The dashboard's /clips/pinned/<id>.mp4 route
	// forwards <id> here so it can play the retained faststart MP4 instead of
	// the fragmented /clips/get stream.
	notifierPinnedBase string
	// Snooze. The proxy forwards /api/snooze* here and injects snoozeToken
	// server-side, so no browser or phone ever holds the secret.
	notifierSnoozeURL string
	// Zone-file acknowledgement/reload API on the notifier.
	notifierZonesBase string
	// Current motorcycle evidence validity and shadow/active lane comparison.
	notifierObservationURL string

	// Mobile app writes (feedback and inbox dispositions) kept in a local
	// SQLite database owned by this service.
	mobileFeedbackEnabled bool
	mobileFeedbackDBPath  string
	// Mobile event pages are a direct, non-persistent projection of the
	// notifier's occurrence-ordered SQLite source.
	mobileEventsEnabled     bool
	mobileEventsSourceURL   string
	mobileEventsSourceToken string
	// The bounded, event-key-only mobile clip route. It reuses the notifier and
	// recorder upstreams but never exposes either address or a client-selected
	// range.
	mobileEventClipsEnabled bool
	mobileEventClipPath     string
	// snoozeToken (SNOOZE_TOKEN, the same value as the notifier's) is injected
	// server-side into every forwarded /api/snooze* request.
	snoozeToken string
	// snoozeActionSecret (SNOOZE_ACTION_SECRET) verifies the short-lived signed
	// tickets on the unauthenticated push-button route
	// (/api/snooze/action?ticket=...). It must match the notifier's
	// SNOOZE_ACTION_SECRET. Empty ⇒ the action route is disabled (404).
	snoozeActionSecret string

	// Upstream base URLs.
	detectorBase string // DETECTOR_URL
	webrtcBase   string // GO2RTC_URL

	// go2rtc API basic-auth credentials (GO2RTC_API_USERNAME/PASSWORD).
	// Injected on every proxy→go2rtc request; never logged, never put in a
	// URL. Both empty is allowed (go2rtc without API auth, the compose
	// default); one without the other is not.
	go2rtcAPIUsername string
	go2rtcAPIPassword string

	maxSSEConsumers int

	// Native live video for the iPhone app in direct mode (native_live.go).
	// Empty liveCandidateHost (LIVE_CANDIDATE_HOST) keeps it off. When set it
	// is the private IPv4 address go2rtc advertises as its only ICE candidate,
	// and liveMediaPort (LIVE_WEBRTC_PORT) the host port that candidate uses.
	liveCandidateHost string
	liveMediaPort     int
	liveMediaPortRaw  string

	// MQTT-to-browser detections bridge. Off is the safe default and opens no
	// broker socket.
	mqttBridgeMode mqttBridgeMode
	mqttBrokerHost string
	mqttBrokerPort int
	// Preserve the raw numeric inputs so Validate can reject typos instead of
	// silently falling back to defaults through envInt.
	mqttBrokerPortRaw  string
	mqttMaxFrameAgeRaw string
	mqttTopic          string
	mqttClientID       string
	mqttUsername       string
	mqttPassword       string
	mqttMaxFrameAge    time.Duration

	// WebSocket tunnel targets (derived from detectorBase / webrtcBase).
	// Separate fields so tests can point them at fake TCP listeners.
	detectorHost   string
	detectorWSPort int
	go2rtcHost     string
	webrtcWSPort   int
}

func (c config) effectiveMQTTBridgeMode() mqttBridgeMode {
	if c.mqttBridgeMode == "" {
		return mqttBridgeOff
	}
	return c.mqttBridgeMode
}

// Defaults for running the binary directly on the board, next to the compose
// stack's published loopback ports. The compose file overrides all of them
// with the service names.
const (
	defaultDetectorURL = "http://127.0.0.1:9090"
	defaultGo2RTCURL   = "http://127.0.0.1:1984"
	defaultNotifierURL = "http://127.0.0.1:9093"
	defaultRecorderURL = "http://127.0.0.1:9996"
)

func loadConfig() config {
	port := envInt("LISTEN_PORT", 8080)

	// Static root: default to web/ next to this source file (go run), or
	// next to the binary.
	staticRoot := os.Getenv("STATIC_ROOT")
	if staticRoot == "" {
		if _, srcFile, _, ok := runtime.Caller(0); ok {
			staticRoot = filepath.Join(filepath.Dir(srcFile), "web")
		} else {
			exe, _ := os.Executable()
			staticRoot = filepath.Join(filepath.Dir(exe), "web")
		}
	}
	stateDir := os.Getenv("STATE_DIR")
	if stateDir == "" {
		stateRoot := os.Getenv("XDG_STATE_HOME")
		if stateRoot == "" {
			if home, err := os.UserHomeDir(); err == nil {
				stateRoot = filepath.Join(home, ".local", "state")
			} else {
				stateRoot = os.TempDir()
			}
		}
		stateDir = filepath.Join(stateRoot, "swift-edge-vision-dashboard")
	}
	mobileFeedbackDBPath := os.Getenv("MOBILE_FEEDBACK_DB_PATH")
	if mobileFeedbackDBPath == "" {
		mobileFeedbackDBPath = filepath.Join(stateDir, "mobile-feedback.db")
	}

	detectorBase := strings.TrimRight(envOr("DETECTOR_URL", defaultDetectorURL), "/")
	webrtcBase := strings.TrimRight(envOr("GO2RTC_URL", defaultGo2RTCURL), "/")
	notifierBase := strings.TrimRight(envOr("NOTIFIER_URL", defaultNotifierURL), "/")
	detectorHost, detectorPort := splitBaseURL(detectorBase, 9090)
	go2rtcHost, go2rtcPort := splitBaseURL(webrtcBase, 1984)

	authToken, authTokenErr := secretFromEnvOrFile("DASHBOARD_TOKEN")
	authTokenErrText := ""
	if authTokenErr != nil {
		authTokenErrText = authTokenErr.Error()
	}

	return config{
		port:                    port,
		staticRoot:              staticRoot,
		stateDir:                stateDir,
		zoneSpecPath:            os.Getenv("ZONE_SPEC_PATH"),
		listenAddr:              envOr("LISTEN_ADDR", "127.0.0.1"),
		authMode:                authMode(strings.ToLower(envOr("AUTH_MODE", string(authModeNone)))),
		authToken:               authToken,
		authTokenErr:            authTokenErrText,
		corsOrigins:             splitCSV(os.Getenv("CORS_ORIGINS")),
		trustedClientCIDRs:      splitCSV(os.Getenv("TRUSTED_CLIENT_CIDRS")),
		authNoneAllowNetworks:   os.Getenv("AUTH_NONE_ALLOW_NETWORKS") == "1",
		allowedHosts:            splitCSV(os.Getenv("ALLOWED_HOSTS")),
		labelsPath:              os.Getenv("LABELS_PATH"),
		clipPlaybackBase:        strings.TrimRight(envOr("RECORDER_URL", defaultRecorderURL), "/"),
		notifierEventsURL:       notifierBase + "/api/events/stream",
		notifierHistoryURL:      notifierBase + "/api/events/history",
		notifierPinnedBase:      notifierBase + "/api/events/pinned/",
		notifierSnoozeURL:       notifierBase + "/api/snooze",
		notifierZonesBase:       notifierBase + "/api/zones",
		notifierObservationURL:  notifierBase + "/api/presence/motorcycle-observation",
		mobileFeedbackEnabled:   os.Getenv("MOBILE_FEEDBACK_ENABLED") == "1",
		mobileFeedbackDBPath:    mobileFeedbackDBPath,
		mobileEventsEnabled:     os.Getenv("MOBILE_EVENTS_ENABLED") == "1",
		mobileEventsSourceURL:   notifierBase + "/api/events/mobile-source/v1",
		mobileEventsSourceToken: os.Getenv("HISTORY_V2_TOKEN"),
		mobileEventClipsEnabled: os.Getenv("MOBILE_EVENT_CLIPS_ENABLED") == "1",
		mobileEventClipPath:     envOr("MOBILE_EVENT_CLIP_PATH", defaultStreamName),
		snoozeToken:             os.Getenv("SNOOZE_TOKEN"),
		snoozeActionSecret:      os.Getenv("SNOOZE_ACTION_SECRET"),
		detectorBase:            detectorBase,
		detectorHost:            detectorHost,
		detectorWSPort:          detectorPort,
		webrtcBase:              webrtcBase,
		go2rtcHost:              go2rtcHost,
		webrtcWSPort:            go2rtcPort,
		go2rtcAPIUsername:       os.Getenv("GO2RTC_API_USERNAME"),
		go2rtcAPIPassword:       os.Getenv("GO2RTC_API_PASSWORD"),
		maxSSEConsumers:         envInt("MAX_SSE_CONSUMERS", 20),
		liveCandidateHost:       strings.TrimSpace(os.Getenv("LIVE_CANDIDATE_HOST")),
		liveMediaPort:           envInt("LIVE_WEBRTC_PORT", defaultLiveMediaPort),
		liveMediaPortRaw:        os.Getenv("LIVE_WEBRTC_PORT"),
		mqttBridgeMode:          mqttBridgeMode(strings.ToLower(envOr("MQTT_BRIDGE_MODE", string(mqttBridgeOff)))),
		mqttBrokerHost:          envOr("MQTT_BROKER_HOST", "127.0.0.1"),
		mqttBrokerPort:          envInt("MQTT_BROKER_PORT", 1883),
		mqttBrokerPortRaw:       os.Getenv("MQTT_BROKER_PORT"),
		mqttTopic:               envOr("MQTT_DETECTIONS_TOPIC", "sev/camera/detections"),
		mqttClientID:            envOr("MQTT_CLIENT_ID", "swift-edge-vision-dashboard"),
		mqttUsername:            os.Getenv("MQTT_USERNAME"),
		mqttPassword:            os.Getenv("MQTT_PASSWORD"),
		mqttMaxFrameAge:         time.Duration(envInt("MQTT_MAX_FRAME_AGE_MS", 2000)) * time.Millisecond,
		mqttMaxFrameAgeRaw:      os.Getenv("MQTT_MAX_FRAME_AGE_MS"),
	}
}

// splitBaseURL returns the host and port of an http(s) base URL, with def as the
// port when the URL names none. An unparseable URL yields ("", def); Validate
// rejects it.
func splitBaseURL(base string, def int) (string, int) {
	u, err := url.Parse(base)
	if err != nil {
		return "", def
	}
	port := def
	if p := u.Port(); p != "" {
		if n, err := strconv.Atoi(p); err == nil {
			port = n
		}
	} else if u.Scheme == "https" {
		port = 443
	} else if u.Scheme == "http" {
		port = 80
	}
	return u.Hostname(), port
}

// isLoopbackHost reports whether host is a loopback address (127.0.0.0/8 or ::1).
// An unparseable / non-IP host (e.g. a hostname) is treated as NON-loopback —
// fail-closed: we only relax the auth requirement for addresses we can prove
// are loopback.
func isLoopbackHost(host string) bool {
	if host == "" {
		return false
	}
	ip := net.ParseIP(host)
	if ip == nil {
		return false
	}
	return ip.IsLoopback()
}

// Validate enforces the fail-closed bind discipline.
//
// Rule: binding any non-loopback address requires AUTH_MODE=token (with a
// token) or a TRUSTED_CLIENT_CIDRS source allowlist. A misconfiguration here
// must crash at startup, never silently downgrade.
func (c config) Validate() error {
	switch c.authMode {
	case authModeNone, authModeToken:
	default:
		return fmt.Errorf("invalid AUTH_MODE %q (want %q or %q)", c.authMode, authModeNone, authModeToken)
	}
	if c.authTokenErr != "" {
		return fmt.Errorf("DASHBOARD_TOKEN: %s", c.authTokenErr)
	}
	if c.authMode == authModeToken && !validPrivateSourceToken(c.authToken) {
		return fmt.Errorf("AUTH_MODE=token requires a 32-256 byte printable DASHBOARD_TOKEN (or DASHBOARD_TOKEN_FILE)")
	}
	if _, err := parseTrustedNetworks(c.trustedClientCIDRs); err != nil {
		return err
	}
	if err := validateGo2RTCCredentials(c.go2rtcAPIUsername, c.go2rtcAPIPassword); err != nil {
		return err
	}
	for name, raw := range map[string]string{
		"DETECTOR_URL": c.detectorBase,
		"GO2RTC_URL":   c.webrtcBase,
		"RECORDER_URL": c.clipPlaybackBase,
	} {
		if raw == "" {
			continue // config literals in tests
		}
		if err := validateUpstreamBase(raw); err != nil {
			return fmt.Errorf("invalid %s: %w", name, err)
		}
	}
	if c.zoneSpecPath != "" {
		if err := validateZoneSpecPath(c.zoneSpecPath); err != nil {
			return fmt.Errorf("invalid ZONE_SPEC_PATH: %w", err)
		}
	}
	if c.mobileFeedbackEnabled {
		if err := validateStateFilePath(c.mobileFeedbackDBPath); err != nil {
			return fmt.Errorf("invalid MOBILE_FEEDBACK_DB_PATH: %w", err)
		}
	}
	if c.mobileEventsEnabled {
		parsed, err := url.Parse(c.mobileEventsSourceURL)
		if err != nil || (parsed.Scheme != "http" && parsed.Scheme != "https") || parsed.Host == "" || parsed.User != nil {
			return fmt.Errorf("MOBILE_EVENTS_ENABLED=1 requires a valid HTTP(S) NOTIFIER_URL")
		}
		if !validPrivateSourceToken(c.mobileEventsSourceToken) {
			return fmt.Errorf("MOBILE_EVENTS_ENABLED=1 requires a 32-256 byte printable HISTORY_V2_TOKEN")
		}
	}
	if c.mobileEventClipsEnabled {
		if !c.mobileEventsEnabled {
			return fmt.Errorf("MOBILE_EVENT_CLIPS_ENABLED=1 requires MOBILE_EVENTS_ENABLED=1")
		}
		for name, raw := range map[string]string{
			"RECORDER_URL":         c.clipPlaybackBase,
			"notifier pinned base": c.notifierPinnedBase,
		} {
			if parseMobileClipBase(raw) == nil {
				return fmt.Errorf("MOBILE_EVENT_CLIPS_ENABLED=1 requires a valid HTTP(S) %s", name)
			}
		}
		if !clipPathRE.MatchString(c.mobileEventClipPath) {
			return fmt.Errorf("MOBILE_EVENT_CLIPS_ENABLED=1 requires a valid MOBILE_EVENT_CLIP_PATH")
		}
	}
	if err := c.validateNativeLive(); err != nil {
		return err
	}
	switch c.effectiveMQTTBridgeMode() {
	case mqttBridgeOff, mqttBridgeShadow, mqttBridgeServe:
	default:
		return fmt.Errorf("invalid MQTT_BRIDGE_MODE %q (want off, shadow, or serve)", c.mqttBridgeMode)
	}
	if c.effectiveMQTTBridgeMode() != mqttBridgeOff {
		if c.mqttBrokerPortRaw != "" {
			if _, err := strconv.Atoi(c.mqttBrokerPortRaw); err != nil {
				return fmt.Errorf("invalid MQTT_BROKER_PORT %q: %w", c.mqttBrokerPortRaw, err)
			}
		}
		if c.mqttMaxFrameAgeRaw != "" {
			if _, err := strconv.Atoi(c.mqttMaxFrameAgeRaw); err != nil {
				return fmt.Errorf("invalid MQTT_MAX_FRAME_AGE_MS %q: %w", c.mqttMaxFrameAgeRaw, err)
			}
		}
		if c.mqttBrokerHost == "" || c.mqttBrokerPort < 1 || c.mqttBrokerPort > 65535 {
			return fmt.Errorf("MQTT bridge requires a valid broker host and port")
		}
		if c.mqttTopic == "" || c.mqttClientID == "" || c.mqttMaxFrameAge <= 0 {
			return fmt.Errorf("MQTT bridge requires topic, client ID, and positive frame age")
		}
		if c.mqttPassword != "" && c.mqttUsername == "" {
			return fmt.Errorf("MQTT_PASSWORD requires MQTT_USERNAME")
		}
	}

	loopback := isLoopbackHost(c.listenAddr)
	authed := c.authMode == authModeToken && c.authToken != ""
	sourceRestricted := len(c.trustedClientCIDRs) > 0
	if !loopback && !authed && !sourceRestricted {
		return fmt.Errorf(
			"refusing to bind %s without AUTH_MODE=token or TRUSTED_CLIENT_CIDRS; "+
				"AUTH_MODE=none is permitted only on loopback or behind a source allowlist",
			net.JoinHostPort(c.listenAddr, strconv.Itoa(c.port)),
		)
	}
	// Without a token, only the host itself may reach the dashboard: every
	// allowlist entry must be loopback or a single address (in compose, the
	// Docker bridge gateway that forwards host-local connections). A LAN range
	// needs AUTH_MODE=token or an explicit opt-in.
	if c.authMode == authModeNone && !loopback && !c.authNoneAllowNetworks {
		networks, _ := parseTrustedNetworks(c.trustedClientCIDRs)
		for _, network := range networks {
			ones, bits := network.Mask.Size()
			if network.IP.IsLoopback() || ones == bits {
				continue
			}
			return fmt.Errorf(
				"AUTH_MODE=none with TRUSTED_CLIENT_CIDRS entry %s would let every address in it use the dashboard without a token; "+
					"use AUTH_MODE=token, list single addresses only, or set AUTH_NONE_ALLOW_NETWORKS=1 to accept that",
				network.String())
		}
	}
	return nil
}

// validateUpstreamBase accepts an absolute http(s) base URL with a host and no
// userinfo, query or fragment. Handlers append paths to it, so anything past
// the path would silently change the request; credentials in the URL would end
// up in logs and process listings.
func validateUpstreamBase(raw string) error {
	u, err := url.Parse(raw)
	if err != nil {
		return fmt.Errorf("not a URL")
	}
	if u.Scheme != "http" && u.Scheme != "https" {
		return fmt.Errorf("scheme must be http or https")
	}
	if u.Host == "" || u.Hostname() == "" || u.Opaque != "" {
		return fmt.Errorf("must be an absolute URL with a host")
	}
	if u.User != nil {
		return fmt.Errorf("must not contain credentials")
	}
	if u.RawQuery != "" || u.ForceQuery || u.Fragment != "" {
		return fmt.Errorf("must not contain a query or fragment")
	}
	return nil
}

func validateStateFilePath(path string) error {
	if path == "" || !filepath.IsAbs(path) || filepath.Clean(path) != path || path == string(filepath.Separator) {
		return fmt.Errorf("path must be a clean absolute file path")
	}
	for _, r := range path {
		if r < 0x20 || r == 0x7f {
			return fmt.Errorf("path must not contain control characters")
		}
	}
	return nil
}

func validateZoneSpecPath(path string) error {
	if path == "" {
		return fmt.Errorf("path is required")
	}
	if !filepath.IsAbs(path) {
		return fmt.Errorf("path must be absolute")
	}
	if filepath.Clean(path) != path || path == string(filepath.Separator) {
		return fmt.Errorf("path must be a clean absolute file path")
	}
	for _, r := range path {
		if r < 0x20 || r == 0x7f {
			return fmt.Errorf("path must not contain control characters")
		}
	}
	return nil
}

func validPrivateSourceToken(token string) bool {
	if len(token) < 32 || len(token) > 256 {
		return false
	}
	for _, b := range []byte(token) {
		if b < 0x21 || b > 0x7e {
			return false
		}
	}
	return true
}

// splitCSV splits a comma-separated env value into trimmed, non-empty parts.
func splitCSV(v string) []string {
	if v == "" {
		return nil
	}
	parts := strings.Split(v, ",")
	out := make([]string, 0, len(parts))
	for _, p := range parts {
		if p = strings.TrimSpace(p); p != "" {
			out = append(out, p)
		}
	}
	return out
}

// secretFromEnvOrFile returns the variable key, or the trimmed contents of the
// file named by key_FILE. Setting both is an error. The value never appears in
// an error.
func secretFromEnvOrFile(key string) (string, error) {
	value, file := os.Getenv(key), os.Getenv(key+"_FILE")
	switch {
	case value != "" && file != "":
		return "", fmt.Errorf("set %s or %s_FILE, not both", key, key)
	case file == "":
		return value, nil
	}
	raw, err := os.ReadFile(file)
	if err != nil {
		return "", fmt.Errorf("%s_FILE cannot be read: %w", key, err)
	}
	return strings.TrimSpace(string(raw)), nil
}

func envOr(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}

func envInt(key string, def int) int {
	if v := os.Getenv(key); v != "" {
		if n, err := strconv.Atoi(v); err == nil {
			return n
		}
	}
	return def
}
