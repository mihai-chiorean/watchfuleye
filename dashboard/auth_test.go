package main

import (
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
)

// testToken is 40 printable bytes, inside the 32-256 byte bound.
const testToken = "test-token-0123456789abcdefghijklmnopqrs"

func okHandler() http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ok"))
	})
}

func tokenMiddleware() *authMiddleware {
	return newAuthMiddleware(config{authMode: authModeToken, authToken: testToken})
}

func TestAuthMiddleware(t *testing.T) {
	h := tokenMiddleware().Wrap(okHandler())

	tests := []struct {
		name     string
		authHdr  string
		wantCode int
	}{
		{"missing token", "", http.StatusUnauthorized},
		{"malformed header", "Token abc", http.StatusUnauthorized},
		{"bearer empty", "Bearer ", http.StatusUnauthorized},
		{"invalid token", "Bearer wrong", http.StatusUnauthorized},
		{"token prefix only", "Bearer " + testToken[:20], http.StatusUnauthorized},
		{"valid token", "Bearer " + testToken, http.StatusOK},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			req := httptest.NewRequest(http.MethodGet, "/detector/x", nil)
			if tc.authHdr != "" {
				req.Header.Set("Authorization", tc.authHdr)
			}
			w := httptest.NewRecorder()
			h.ServeHTTP(w, req)
			if w.Code != tc.wantCode {
				t.Fatalf("got %d, want %d", w.Code, tc.wantCode)
			}
			if w.Code == http.StatusUnauthorized && w.Header().Get("WWW-Authenticate") == "" {
				t.Error("401 without WWW-Authenticate")
			}
		})
	}
}

func TestAuthMiddleware_Disabled_PassThrough(t *testing.T) {
	h := newAuthMiddleware(config{authMode: authModeNone}).Wrap(okHandler())
	w := httptest.NewRecorder()
	h.ServeHTTP(w, httptest.NewRequest(http.MethodPut, "/zones/spec.json", nil))
	if w.Code != http.StatusOK {
		t.Fatalf("none mode should pass through, got %d", w.Code)
	}
}

func TestAuthMiddleware_OptionsNeverReachesHandler(t *testing.T) {
	for _, mw := range []*authMiddleware{tokenMiddleware(), {}} {
		called := false
		h := mw.Wrap(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { called = true }))

		preflight := httptest.NewRequest(http.MethodOptions, "/detector/api/detections/stream", nil)
		preflight.Header.Set("Access-Control-Request-Method", "GET")
		w := httptest.NewRecorder()
		h.ServeHTTP(w, preflight)
		if w.Code != http.StatusNoContent {
			t.Fatalf("preflight = %d, want 204", w.Code)
		}

		plain := httptest.NewRequest(http.MethodOptions, "/detector/api/detections/stream", nil)
		w = httptest.NewRecorder()
		h.ServeHTTP(w, plain)
		if w.Code != http.StatusMethodNotAllowed {
			t.Fatalf("OPTIONS without Access-Control-Request-Method = %d, want 405", w.Code)
		}
		if called {
			t.Fatal("an OPTIONS request reached the protected handler")
		}
	}
}

func TestAuthMiddleware_StreamQueryToken(t *testing.T) {
	h := tokenMiddleware().Wrap(okHandler())

	// A WS upgrade request with the token in the query param is accepted —
	// browsers can't set Authorization on the WebSocket handshake.
	reqWS := httptest.NewRequest(http.MethodGet, "/webrtc/api/ws?access_token="+testToken, nil)
	reqWS.Header.Set("Upgrade", "websocket")
	reqWS.Header.Set("Connection", "Upgrade")
	wWS := httptest.NewRecorder()
	h.ServeHTTP(wWS, reqWS)
	if wWS.Code != http.StatusOK {
		t.Fatalf("WS query token: got %d, want 200", wWS.Code)
	}

	// A plain GET (e.g. an EventSource/SSE stream) with the token in the query
	// param is accepted too — EventSource also can't set an Authorization header.
	reqGET := httptest.NewRequest(http.MethodGet, "/api/events/stream?access_token="+testToken, nil)
	wGET := httptest.NewRecorder()
	h.ServeHTTP(wGET, reqGET)
	if wGET.Code != http.StatusOK {
		t.Fatalf("GET (SSE) query token: got %d, want 200", wGET.Code)
	}

	// A wrong query token is rejected.
	reqBad := httptest.NewRequest(http.MethodGet, "/api/events/stream?access_token=nope", nil)
	wBad := httptest.NewRecorder()
	h.ServeHTTP(wBad, reqBad)
	if wBad.Code != http.StatusUnauthorized {
		t.Fatalf("bad query token: got %d, want 401", wBad.Code)
	}

	// A MUTATING method must NOT honor the query-param token: fetch can set the
	// Authorization header for those, so the token must never live in the URL.
	for _, method := range []string{http.MethodPut, http.MethodPost} {
		req := httptest.NewRequest(method, "/zones/spec.json?access_token="+testToken, nil)
		w := httptest.NewRecorder()
		h.ServeHTTP(w, req)
		if w.Code != http.StatusUnauthorized {
			t.Fatalf("%s query token must be rejected, got %d", method, w.Code)
		}
	}
}

func TestBearerToken(t *testing.T) {
	tests := []struct {
		in      string
		wantTok string
		wantOK  bool
	}{
		{"Bearer abc", "abc", true},
		{"bearer abc", "abc", true}, // case-insensitive scheme
		{"Bearer  abc ", "abc", true},
		{"", "", false},
		{"Bearer", "", false},
		{"Bearer ", "", false},
		{"Basic abc", "", false},
	}
	for _, tc := range tests {
		gotTok, gotOK := bearerToken(tc.in)
		if gotOK != tc.wantOK || gotTok != tc.wantTok {
			t.Errorf("bearerToken(%q) = (%q,%v), want (%q,%v)", tc.in, gotTok, gotOK, tc.wantTok, tc.wantOK)
		}
	}
}

// ─────────────────────────────────────────────────────────────────────────────
// Startup guard — fail-closed bind discipline (config.Validate)
// ─────────────────────────────────────────────────────────────────────────────

func TestConfigValidate(t *testing.T) {
	base := func() config {
		return config{port: 8080, listenAddr: "127.0.0.1", authMode: authModeNone}
	}

	tests := []struct {
		name    string
		mutate  func(c *config)
		wantErr bool
	}{
		{
			name:    "loopback + none is allowed",
			mutate:  func(c *config) { c.listenAddr = "127.0.0.1"; c.authMode = authModeNone },
			wantErr: false,
		},
		{
			name:    "ipv6 loopback + none is allowed",
			mutate:  func(c *config) { c.listenAddr = "::1"; c.authMode = authModeNone },
			wantErr: false,
		},
		{
			name:    "non-loopback + none REFUSED",
			mutate:  func(c *config) { c.listenAddr = "0.0.0.0"; c.authMode = authModeNone },
			wantErr: true,
		},
		{
			name: "non-loopback + none + loopback and the bridge gateway allowed",
			mutate: func(c *config) {
				c.listenAddr = "0.0.0.0"
				c.authMode = authModeNone
				c.trustedClientCIDRs = []string{"127.0.0.0/8", "::1/128", "172.30.83.1/32"}
			},
			wantErr: false,
		},
		{
			name: "non-loopback + none + a LAN range REFUSED",
			mutate: func(c *config) {
				c.listenAddr = "0.0.0.0"
				c.authMode = authModeNone
				c.trustedClientCIDRs = []string{"127.0.0.0/8", "10.0.0.0/8"}
			},
			wantErr: true,
		},
		{
			name: "non-loopback + none + a LAN range with the explicit opt-in allowed",
			mutate: func(c *config) {
				c.listenAddr = "0.0.0.0"
				c.authMode = authModeNone
				c.trustedClientCIDRs = []string{"10.0.0.0/8"}
				c.authNoneAllowNetworks = true
			},
			wantErr: false,
		},
		{
			name: "non-loopback + token + a LAN range allowed",
			mutate: func(c *config) {
				c.listenAddr = "0.0.0.0"
				c.authMode = authModeToken
				c.authToken = testToken
				c.trustedClientCIDRs = []string{"10.0.0.0/8"}
			},
			wantErr: false,
		},
		{
			name: "invalid trusted source network REFUSED",
			mutate: func(c *config) {
				c.trustedClientCIDRs = []string{"not-a-cidr"}
			},
			wantErr: true,
		},
		{
			name:    "non-loopback + token allowed",
			mutate:  func(c *config) { c.listenAddr = "0.0.0.0"; c.authMode = authModeToken; c.authToken = testToken },
			wantErr: false,
		},
		{
			name:    "token mode WITHOUT a token REFUSED",
			mutate:  func(c *config) { c.listenAddr = "0.0.0.0"; c.authMode = authModeToken },
			wantErr: true,
		},
		{
			name:    "token mode with a short token REFUSED",
			mutate:  func(c *config) { c.authMode = authModeToken; c.authToken = "short" },
			wantErr: true,
		},
		{
			name:    "token mode with whitespace in the token REFUSED",
			mutate:  func(c *config) { c.authMode = authModeToken; c.authToken = testToken + " x" },
			wantErr: true,
		},
		{
			name:    "unreadable token file REFUSED",
			mutate:  func(c *config) { c.authTokenErr = "DASHBOARD_TOKEN_FILE cannot be read" },
			wantErr: true,
		},
		{
			name:    "hostname (non-IP) treated as non-loopback, none REFUSED",
			mutate:  func(c *config) { c.listenAddr = "dashboard.example"; c.authMode = authModeNone },
			wantErr: true,
		},
		{
			name:    "specific LAN IP + none REFUSED",
			mutate:  func(c *config) { c.listenAddr = "10.0.0.50"; c.authMode = authModeNone },
			wantErr: true,
		},
		{
			name:    "invalid auth mode REFUSED",
			mutate:  func(c *config) { c.authMode = authMode("bogus") },
			wantErr: true,
		},
		{
			name:    "relative ZoneSpec path REFUSED",
			mutate:  func(c *config) { c.zoneSpecPath = "data/scene/zones.json" },
			wantErr: true,
		},
		{
			name:    "upstream URL with credentials REFUSED",
			mutate:  func(c *config) { c.detectorBase = "http://user:pass@detector:9090" },
			wantErr: true,
		},
		{
			name:    "upstream URL with a query REFUSED",
			mutate:  func(c *config) { c.webrtcBase = "http://go2rtc:1984?x=1" },
			wantErr: true,
		},
		{
			name:    "upstream URL that is not http REFUSED",
			mutate:  func(c *config) { c.clipPlaybackBase = "ftp://recorder:9996" },
			wantErr: true,
		},
		{
			name: "compose service names are valid upstreams",
			mutate: func(c *config) {
				c.detectorBase = "http://detector:9090"
				c.webrtcBase = "http://go2rtc:1984"
				c.clipPlaybackBase = "http://recorder:9996"
			},
			wantErr: false,
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			c := base()
			tc.mutate(&c)
			err := c.Validate()
			if (err != nil) != tc.wantErr {
				t.Fatalf("Validate() err = %v, wantErr = %v", err, tc.wantErr)
			}
		})
	}
}

func TestDashboardTokenFromFile(t *testing.T) {
	path := filepath.Join(t.TempDir(), "token")
	if err := os.WriteFile(path, []byte(testToken+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("DASHBOARD_TOKEN", "")
	t.Setenv("DASHBOARD_TOKEN_FILE", path)
	t.Setenv("AUTH_MODE", "token")
	cfg := loadConfig()
	if cfg.authToken != testToken {
		t.Fatalf("token from file not loaded (trimmed)")
	}
	if err := cfg.Validate(); err != nil {
		t.Fatalf("Validate: %v", err)
	}

	t.Setenv("DASHBOARD_TOKEN", testToken)
	if err := loadConfig().Validate(); err == nil {
		t.Fatal("setting both DASHBOARD_TOKEN and DASHBOARD_TOKEN_FILE must fail")
	}
}

func TestIsLoopbackHost(t *testing.T) {
	tests := []struct {
		host string
		want bool
	}{
		{"127.0.0.1", true},
		{"127.5.6.7", true},
		{"::1", true},
		{"0.0.0.0", false},
		{"10.1.1.1", false},
		{"dashboard.example", false}, // hostname — fail-closed, not loopback
		{"", false},
	}
	for _, tc := range tests {
		if got := isLoopbackHost(tc.host); got != tc.want {
			t.Errorf("isLoopbackHost(%q) = %v, want %v", tc.host, got, tc.want)
		}
	}
}

func TestSplitCSV(t *testing.T) {
	got := splitCSV(" a , b ,, c,")
	want := []string{"a", "b", "c"}
	if len(got) != len(want) {
		t.Fatalf("splitCSV len = %d, want %d (%v)", len(got), len(want), got)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Errorf("splitCSV[%d] = %q, want %q", i, got[i], want[i])
		}
	}
	if splitCSV("") != nil {
		t.Error("splitCSV(\"\") should be nil")
	}
}

func TestNewAuthMiddleware(t *testing.T) {
	mw := newAuthMiddleware(config{authMode: authModeNone})
	if mw.enabled || mw.mode() != "none" {
		t.Error("none mode should be disabled")
	}
	mw2 := tokenMiddleware()
	if !mw2.enabled || mw2.mode() != "token" {
		t.Error("token mode should be enabled")
	}
}

func TestWhoamiReportsAuthMode(t *testing.T) {
	for _, tc := range []struct {
		cfg  config
		want string
	}{
		{config{authMode: authModeNone}, `{"auth":"none"}` + "\n"},
		{config{authMode: authModeToken, authToken: testToken}, `{"auth":"token"}` + "\n"},
	} {
		cfg := newTestConfig(t, "", "")
		cfg.authMode, cfg.authToken = tc.cfg.authMode, tc.cfg.authToken
		mux := buildMux(cfg, newAuthMiddleware(cfg))
		w := httptest.NewRecorder()
		mux.ServeHTTP(w, httptest.NewRequest(http.MethodGet, "/whoami", nil))
		if w.Code != http.StatusOK || w.Body.String() != tc.want {
			t.Errorf("whoami = %d %q, want %q", w.Code, w.Body.String(), tc.want)
		}
		// A protected route behind token mode answers 401 without the token.
		if tc.cfg.authMode == authModeToken {
			w := httptest.NewRecorder()
			mux.ServeHTTP(w, httptest.NewRequest(http.MethodGet, "/api/events/history", nil))
			if w.Code != http.StatusUnauthorized {
				t.Errorf("protected route without token = %d, want 401", w.Code)
			}
			for token, want := range map[string]int{"": http.StatusUnauthorized, "wrong-token": http.StatusUnauthorized, testToken: http.StatusNoContent} {
				req := httptest.NewRequest(http.MethodGet, "/whoami/check", nil)
				if token != "" {
					req.Header.Set("Authorization", "Bearer "+token)
				}
				w := httptest.NewRecorder()
				mux.ServeHTTP(w, req)
				if w.Code != want {
					t.Errorf("whoami/check with %q = %d, want %d", token, w.Code, want)
				}
			}
		}
	}
}
