package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
)

const (
	testLiveHost = "192.168.50.20"
	testLivePort = 18555
	testEpoch    = "de305d54-75b4-431b-adb2-eb6b9e546014"
)

// testOffer is a minimal recvonly video offer, as the app would send.
const testOffer = "v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\na=group:BUNDLE 0\r\n" +
	"m=video 9 UDP/TLS/RTP/SAVPF 96\r\nc=IN IP4 0.0.0.0\r\na=mid:0\r\na=recvonly\r\n" +
	"a=ice-ufrag:abcd\r\na=ice-pwd:0123456789abcdefghijkl\r\na=rtpmap:96 H264/90000\r\n"

// testAnswer carries every kind of candidate go2rtc can produce: the
// configured LAN host (UDP and TCP), a Docker bridge address, a STUN-learned
// public address, the right host on the wrong port, an IPv6 address, and the
// right address written as an IPv4-mapped IPv6 address.
func testAnswer(host string, port string) string {
	return "v=0\r\no=- 3 4 IN IP4 203.0.113.17\r\ns=-\r\nt=0 0\r\na=group:BUNDLE 0\r\n" +
		"m=video 9 UDP/TLS/RTP/SAVPF 96\r\nc=IN IP4 203.0.113.18\r\na=mid:0\r\na=sendonly\r\n" +
		"a=ice-ufrag:efgh\r\na=ice-pwd:abcdefghijklmnopqrstuv\r\na=rtpmap:96 H264/90000\r\n" +
		"a=candidate:1 1 udp 2130706431 " + host + " " + port + " typ host\r\n" +
		"a=candidate:2 1 tcp 1671430143 " + host + " " + port + " typ host tcptype passive\r\n" +
		"a=candidate:3 1 udp 2130706431 172.30.83.2 8555 typ host\r\n" +
		"a=candidate:4 1 udp 1694498815 203.0.113.7 8555 typ srflx raddr 0.0.0.0 rport 8555\r\n" +
		"a=candidate:5 1 udp 2130706431 " + host + " 9999 typ host\r\n" +
		"a=candidate:6 1 udp 2130706431 fd00::20 " + port + " typ host\r\n" +
		"a=candidate:7 1 udp 2130706431 ::ffff:" + host + " " + port + " typ host\r\n" +
		"a=candidate:8 1 udp 2130706431 " + host + " " + port + " typ host raddr 203.0.113.8 rport 5000\r\n" +
		"a=candidate:9 1 udp 2130706431 " + host + " " + port + " typ host extra 203.0.113.9\r\n" +
		"a=candidate:10 1 udp 2130706431 " + host + " +" + port + " typ host\r\n" +
		"a=candidate:11 1 udp 2130706431 " + host + " 0" + port + " typ host\r\n" +
		"A=candidate:12 1 udp 2130706431 203.0.113.12 " + port + " typ host\r\n" +
		"a=Candidate:13 1 udp 2130706431 203.0.113.13 " + port + " typ host\r\n" +
		"a=candidate :14 1 udp 2130706431 203.0.113.14 " + port + " typ host\r\n" +
		"a=remote-candidates:1 203.0.113.15 " + port + "\r\n" +
		"a=rtcp:9 IN IP4 203.0.113.16\r\n" +
		"a=rtcp-mux\r\n" +
		"a=end-of-candidates\r\n"
}

// fakeWHEPRelay records what reached it and answers with the given handler.
type fakeWHEPRelay struct {
	mu       sync.Mutex
	calls    int
	lastReq  *http.Request
	lastBody []byte
}

func (f *fakeWHEPRelay) server(t *testing.T, answer func(w http.ResponseWriter)) *httptest.Server {
	t.Helper()
	return startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		f.mu.Lock()
		f.calls++
		f.lastReq = r.Clone(r.Context())
		f.lastBody = body
		f.mu.Unlock()
		answer(w)
	})
}

func (f *fakeWHEPRelay) callCount() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.calls
}

func answerWith(status int, body string, headers map[string]string) func(http.ResponseWriter) {
	return func(w http.ResponseWriter) {
		w.Header().Set("Content-Type", "application/sdp")
		for k, v := range headers {
			w.Header().Set(k, v)
		}
		w.WriteHeader(status)
		_, _ = io.WriteString(w, body)
	}
}

// liveTestHandler builds the same chain main() serves, minus the network
// allowlist and access log.
func liveTestHandler(t *testing.T, upstream *httptest.Server, mutate func(*config)) http.Handler {
	t.Helper()
	addr := ""
	if upstream != nil {
		addr = hostPort(upstream)
	}
	cfg := newTestConfig(t, "", addr)
	cfg.authMode = authModeToken
	cfg.authToken = testToken
	cfg.liveCandidateHost = testLiveHost
	cfg.liveMediaPort = testLivePort
	if mutate != nil {
		mutate(&cfg)
	}
	if err := cfg.Validate(); err != nil {
		t.Fatalf("Validate: %v", err)
	}
	return newRequestGuard(cfg).Wrap(recoverMiddleware(buildMux(cfg, newAuthMiddleware(cfg))))
}

func whepRequest(body string) *http.Request {
	req := httptest.NewRequest(http.MethodPost, "/api/v1/live/whep", strings.NewReader(body))
	req.Header.Set("Content-Type", "application/sdp")
	req.Header.Set("Authorization", "Bearer "+testToken)
	return req
}

type mobileErrorBody struct {
	Schema string `json:"schema"`
	Error  struct {
		Code      string `json:"code"`
		Retryable bool   `json:"retryable"`
	} `json:"error"`
}

func decodeMobileError(t *testing.T, w *httptest.ResponseRecorder) mobileErrorBody {
	t.Helper()
	var body mobileErrorBody
	if err := json.Unmarshal(w.Body.Bytes(), &body); err != nil || body.Schema != "swift-edge-vision.error/v1" {
		t.Fatalf("not a typed error (%v): %s", err, w.Body.String())
	}
	return body
}

func TestNativeLiveRoutesAnswerTypedUnavailable(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	mux := buildMux(cfg, newAuthMiddleware(cfg))
	for _, req := range []*http.Request{
		httptest.NewRequest(http.MethodGet, "/api/v1/live/turn-credentials", nil),
		httptest.NewRequest(http.MethodPost, "/api/v1/live/whep", strings.NewReader("v=0\r\n")),
	} {
		w := httptest.NewRecorder()
		mux.ServeHTTP(w, req)
		if w.Code != http.StatusServiceUnavailable {
			t.Fatalf("%s %s = %d, want 503", req.Method, req.URL.Path, w.Code)
		}
		if w.Header().Get("Cache-Control") != "no-store" {
			t.Errorf("%s: Cache-Control = %q", req.URL.Path, w.Header().Get("Cache-Control"))
		}
		if body := decodeMobileError(t, w); body.Error.Code != "native_live_unavailable" || body.Error.Retryable {
			t.Errorf("%s: body = %s", req.URL.Path, w.Body.String())
		}
	}

	w := httptest.NewRecorder()
	mux.ServeHTTP(w, httptest.NewRequest(http.MethodGet, "/api/v1/bootstrap", nil))
	var boot mobileBootstrap
	if err := json.Unmarshal(w.Body.Bytes(), &boot); err != nil {
		t.Fatal(err)
	}
	if boot.Capabilities.NativeLive != (nativeLiveCapability{Enabled: false, Status: "disabled"}) {
		t.Errorf("native_live = %+v, want disabled", boot.Capabilities.NativeLive)
	}
	// Disabled keeps the exact pre-existing shape: no mode or media fields.
	if strings.Contains(w.Body.String(), `"mode"`) || strings.Contains(w.Body.String(), `"media_host"`) {
		t.Errorf("disabled native_live leaks direct-mode fields: %s", w.Body.String())
	}
}

func TestNativeLiveBootstrapDirectMode(t *testing.T) {
	h := liveTestHandler(t, nil, nil)
	req := httptest.NewRequest(http.MethodGet, "/api/v1/bootstrap", nil)
	req.Header.Set("Authorization", "Bearer "+testToken)
	w := httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusOK {
		t.Fatalf("bootstrap = %d", w.Code)
	}
	var raw struct {
		Schema       string `json:"schema"`
		Capabilities struct {
			NativeLive map[string]any `json:"native_live"`
		} `json:"capabilities"`
	}
	if err := json.Unmarshal(w.Body.Bytes(), &raw); err != nil {
		t.Fatal(err)
	}
	if raw.Schema != "swift-edge-vision.bootstrap/v1" {
		t.Errorf("schema = %q, must stay bootstrap/v1", raw.Schema)
	}
	want := map[string]any{"enabled": true, "status": "ready", "mode": "direct", "media_host": testLiveHost, "media_port": float64(testLivePort)}
	if len(raw.Capabilities.NativeLive) != len(want) {
		t.Errorf("native_live = %v, want %v", raw.Capabilities.NativeLive, want)
	}
	for k, v := range want {
		if raw.Capabilities.NativeLive[k] != v {
			t.Errorf("native_live[%q] = %v, want %v", k, raw.Capabilities.NativeLive[k], v)
		}
	}
}

func TestNativeLiveTURNCredentialsInDirectMode(t *testing.T) {
	h := liveTestHandler(t, nil, nil)
	req := httptest.NewRequest(http.MethodGet, "/api/v1/live/turn-credentials", nil)
	req.Header.Set("Authorization", "Bearer "+testToken)
	w := httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusServiceUnavailable || w.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("turn-credentials = %d, Cache-Control %q", w.Code, w.Header().Get("Cache-Control"))
	}
	if body := decodeMobileError(t, w); body.Error.Code != "native_live_unavailable" || body.Error.Retryable {
		t.Errorf("body = %s", w.Body.String())
	}
}

func TestNativeLiveWHEPDirect(t *testing.T) {
	tests := []struct {
		name          string
		go2rtcCreds   bool
		upstreamEpoch string
		wantEpoch     string
	}{
		{name: "epoch passed through", upstreamEpoch: testEpoch, wantEpoch: testEpoch},
		{name: "no epoch upstream, none added"},
		{name: "malformed epoch dropped", upstreamEpoch: "not-a-uuid"},
		{name: "go2rtc credentials replace the app token", go2rtcCreds: true, upstreamEpoch: testEpoch, wantEpoch: testEpoch},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			fake := &fakeWHEPRelay{}
			headers := map[string]string{}
			if tc.upstreamEpoch != "" {
				headers[streamEpochHeader] = tc.upstreamEpoch
			}
			up := fake.server(t, answerWith(http.StatusCreated, testAnswer(testLiveHost, "18555"), headers))
			h := liveTestHandler(t, up, func(c *config) {
				if tc.go2rtcCreds {
					c.go2rtcAPIUsername = "relay"
					c.go2rtcAPIPassword = "relay-password-0123456789"
				}
			})
			req := whepRequest(testOffer)
			req.URL.RawQuery = "access_token=" + testToken + "&src=elsewhere"
			req.Header.Set("Cookie", "session="+testToken)
			req.Header.Set("X-Forwarded-For", "198.51.100.9")
			w := httptest.NewRecorder()
			h.ServeHTTP(w, req)

			if w.Code != http.StatusCreated {
				t.Fatalf("status = %d, body %s", w.Code, w.Body.String())
			}
			if ct := w.Header().Get("Content-Type"); ct != "application/sdp" {
				t.Errorf("Content-Type = %q", ct)
			}
			if w.Header().Get("Cache-Control") != "no-store" {
				t.Errorf("Cache-Control = %q", w.Header().Get("Cache-Control"))
			}
			if got := w.Header().Get(streamEpochHeader); got != tc.wantEpoch {
				t.Errorf("epoch = %q, want %q", got, tc.wantEpoch)
			}
			if n := len(w.Header().Values(streamEpochHeader)); (n == 1) != (tc.wantEpoch != "") || n > 1 {
				t.Errorf("epoch header count = %d", n)
			}
			answer := w.Body.String()
			for _, want := range []string{
				"a=candidate:1 1 udp 2130706431 " + testLiveHost + " 18555 typ host\r\n",
				"a=candidate:2 1 tcp 1671430143 " + testLiveHost + " 18555 typ host tcptype passive\r\n",
				"a=ice-ufrag:efgh\r\n", "a=end-of-candidates\r\n",
			} {
				if !strings.Contains(answer, want) {
					t.Errorf("answer lacks %q:\n%s", want, answer)
				}
			}
			for _, want := range []string{"o=- 3 4 IN IP4 0.0.0.0\r\n", "c=IN IP4 0.0.0.0\r\n", "a=rtcp-mux\r\n"} {
				if !strings.Contains(answer, want) {
					t.Errorf("answer lacks %q:\n%s", want, answer)
				}
			}
			if n := strings.Count(answer, "a=candidate:"); n != 2 {
				t.Errorf("answer has %d candidates, want 2:\n%s", n, answer)
			}
			for _, banned := range []string{"172.30.83.2", "203.0.113.", " 9999 ", "fd00::20", "::ffff:", "raddr", "extra", "+18555", "018555", "a=rtcp:", "remote-candidates", "A=candidate", "Candidate", "candidate :"} {
				if strings.Contains(answer, banned) {
					t.Errorf("answer still carries %q:\n%s", banned, answer)
				}
			}

			if fake.callCount() != 1 {
				t.Fatalf("upstream calls = %d", fake.callCount())
			}
			got := fake.lastReq
			if got.URL.Path != "/api/webrtc" || got.URL.RawQuery != "src=camera" {
				t.Errorf("upstream URL = %s?%s", got.URL.Path, got.URL.RawQuery)
			}
			if got.Method != http.MethodPost || got.Header.Get("Content-Type") != "application/sdp" {
				t.Errorf("upstream %s Content-Type %q", got.Method, got.Header.Get("Content-Type"))
			}
			if !bytes.Equal(fake.lastBody, []byte(testOffer)) {
				t.Errorf("upstream body differs from the offer")
			}
			wantAuth := ""
			if tc.go2rtcCreds {
				wantAuth = "Basic " + base64.StdEncoding.EncodeToString([]byte("relay:relay-password-0123456789"))
			}
			if auth := got.Header.Get("Authorization"); auth != wantAuth {
				t.Errorf("upstream Authorization = %q, want %q", auth, wantAuth)
			}
			for name, values := range got.Header {
				for _, v := range values {
					if strings.Contains(v, testToken) {
						t.Errorf("app token forwarded upstream in %s", name)
					}
				}
			}
			if strings.Contains(got.URL.String(), testToken) || got.Header.Get("Cookie") != "" || got.Header.Get("X-Forwarded-For") != "" {
				t.Errorf("client data forwarded upstream: url %s headers %v", got.URL, got.Header)
			}
		})
	}
}

func TestNativeLiveWHEPRejectsBeforeUpstream(t *testing.T) {
	tests := []struct {
		name     string
		req      func() *http.Request
		wantCode int
		wantType string // typed error code; "" for a plain-text answer
	}{
		{
			name: "no token",
			req: func() *http.Request {
				r := whepRequest(testOffer)
				r.Header.Del("Authorization")
				return r
			},
			wantCode: http.StatusUnauthorized,
		},
		{
			name: "wrong token",
			req: func() *http.Request {
				r := whepRequest(testOffer)
				r.Header.Set("Authorization", "Bearer "+strings.Repeat("x", 40))
				return r
			},
			wantCode: http.StatusUnauthorized,
		},
		{
			name: "token in the query only",
			req: func() *http.Request {
				r := whepRequest(testOffer)
				r.Header.Del("Authorization")
				r.URL.RawQuery = "access_token=" + testToken
				return r
			},
			wantCode: http.StatusUnauthorized,
		},
		{
			name:     "OPTIONS",
			req:      func() *http.Request { return httptest.NewRequest(http.MethodOptions, "/api/v1/live/whep", nil) },
			wantCode: http.StatusMethodNotAllowed,
		},
		{
			name: "OPTIONS preflight",
			req: func() *http.Request {
				r := httptest.NewRequest(http.MethodOptions, "/api/v1/live/whep", strings.NewReader(testOffer))
				r.Header.Set("Access-Control-Request-Method", "POST")
				r.Header.Set("Authorization", "Bearer "+testToken)
				return r
			},
			wantCode: http.StatusMethodNotAllowed,
		},
		{
			// GET falls through to the static catch-all.
			name: "GET",
			req: func() *http.Request {
				r := whepRequest("")
				r.Method = http.MethodGet
				return r
			},
			wantCode: http.StatusNotFound,
		},
		{
			name: "wrong content type",
			req: func() *http.Request {
				r := whepRequest(testOffer)
				r.Header.Set("Content-Type", "application/json")
				return r
			},
			wantCode: http.StatusUnsupportedMediaType,
			wantType: "validation_failed",
		},
		{
			name: "oversize offer",
			req: func() *http.Request {
				return whepRequest(testOffer + strings.Repeat("a=x\r\n", nativeWHEPMaxSDPBytes/5))
			},
			wantCode: http.StatusRequestEntityTooLarge,
			wantType: "validation_failed",
		},
		{name: "empty offer", req: func() *http.Request { return whepRequest("") }, wantCode: http.StatusUnprocessableEntity, wantType: "validation_failed"},
		{name: "JSON offer", req: func() *http.Request { return whepRequest(`{"type":"offer","sdp":"v=0"}`) }, wantCode: http.StatusUnprocessableEntity, wantType: "validation_failed"},
		{name: "no media section", req: func() *http.Request { return whepRequest("v=0\r\no=- 1 2 IN IP4 0.0.0.0\r\n") }, wantCode: http.StatusUnprocessableEntity, wantType: "validation_failed"},
		{name: "NUL byte", req: func() *http.Request { return whepRequest(testOffer + "\x00") }, wantCode: http.StatusUnprocessableEntity, wantType: "validation_failed"},
		{name: "not UTF-8", req: func() *http.Request { return whepRequest(testOffer + "\xff\xfe") }, wantCode: http.StatusUnprocessableEntity, wantType: "validation_failed"},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			fake := &fakeWHEPRelay{}
			up := fake.server(t, answerWith(http.StatusCreated, testAnswer(testLiveHost, "18555"), nil))
			h := liveTestHandler(t, up, nil)
			w := httptest.NewRecorder()
			h.ServeHTTP(w, tc.req())
			if w.Code != tc.wantCode {
				t.Fatalf("status = %d, want %d (%s)", w.Code, tc.wantCode, w.Body.String())
			}
			if tc.wantType != "" {
				if body := decodeMobileError(t, w); body.Error.Code != tc.wantType || body.Error.Retryable {
					t.Errorf("error = %+v", body.Error)
				}
			}
			if fake.callCount() != 0 {
				t.Errorf("request reached go2rtc")
			}
		})
	}
}

func TestNativeLiveWHEPUpstreamFailures(t *testing.T) {
	tests := []struct {
		name          string
		answer        func(http.ResponseWriter)
		closeUpstream bool
		wantCode      string
		wantRetryable bool
	}{
		{name: "stream not found", answer: answerWith(http.StatusNotFound, "stream not found", nil), wantCode: "upstream_rejected", wantRetryable: true},
		{name: "no producer", answer: answerWith(http.StatusInternalServerError, "no producer", nil), wantCode: "upstream_rejected", wantRetryable: true},
		{name: "200 instead of 201", answer: answerWith(http.StatusOK, testAnswer(testLiveHost, "18555"), nil), wantCode: "upstream_rejected", wantRetryable: true},
		{name: "unreachable", closeUpstream: true, wantCode: "upstream_unavailable", wantRetryable: true},
		{name: "answer is not SDP", answer: answerWith(http.StatusCreated, "<html>", nil), wantCode: "invalid_upstream_response"},
		{name: "answer too large", answer: answerWith(http.StatusCreated, testAnswer(testLiveHost, "18555")+strings.Repeat("a=x\r\n", nativeWHEPMaxSDPBytes/5), nil), wantCode: "invalid_upstream_response"},
		{name: "no candidate for the configured host", answer: answerWith(http.StatusCreated, testAnswer("192.168.50.99", "18555"), nil), wantCode: "invalid_upstream_response"},
		{name: "configured host on another port", answer: answerWith(http.StatusCreated, testAnswer(testLiveHost, "8555"), nil), wantCode: "invalid_upstream_response"},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			fake := &fakeWHEPRelay{}
			answer := tc.answer
			if answer == nil {
				answer = answerWith(http.StatusCreated, "", nil)
			}
			up := fake.server(t, answer)
			h := liveTestHandler(t, up, nil)
			if tc.closeUpstream {
				up.Close()
			}
			w := httptest.NewRecorder()
			h.ServeHTTP(w, whepRequest(testOffer))
			if w.Code != http.StatusBadGateway {
				t.Fatalf("status = %d, want 502 (%s)", w.Code, w.Body.String())
			}
			if w.Header().Get("Cache-Control") != "no-store" {
				t.Errorf("Cache-Control = %q", w.Header().Get("Cache-Control"))
			}
			body := decodeMobileError(t, w)
			if body.Error.Code != tc.wantCode || body.Error.Retryable != tc.wantRetryable {
				t.Errorf("error = %+v, want %s retryable=%v", body.Error, tc.wantCode, tc.wantRetryable)
			}
			if w.Header().Get(streamEpochHeader) != "" {
				t.Errorf("error carries an epoch")
			}
		})
	}
}

func TestNativeLiveWHEPBusy(t *testing.T) {
	var calls atomic.Int32
	up := startFakeServer(t, func(w http.ResponseWriter, _ *http.Request) { calls.Add(1) })
	cfg := newTestConfig(t, "", hostPort(up))
	cfg.liveCandidateHost = testLiveHost
	cfg.liveMediaPort = testLivePort
	n := newNativeLiveAPI(cfg)
	for range nativeWHEPMaxInFlight {
		n.slots <- struct{}{}
	}
	w := httptest.NewRecorder()
	n.serveWHEP(w, whepRequest(testOffer))
	if w.Code != http.StatusServiceUnavailable {
		t.Fatalf("status = %d", w.Code)
	}
	if body := decodeMobileError(t, w); body.Error.Code != "live_busy" || !body.Error.Retryable {
		t.Errorf("error = %+v", body.Error)
	}
	if calls.Load() != 0 {
		t.Errorf("busy request reached go2rtc")
	}
}

// Finding: in AUTH_MODE=none the request guard refuses the app (no Origin, no
// Sec-Fetch-Site) while the bootstrap said ready. Direct mode now requires a
// token, so the combination cannot start.
func TestNativeLiveRequiresTokenAuth(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	cfg.liveCandidateHost = testLiveHost
	cfg.liveMediaPort = testLivePort
	err := cfg.Validate()
	if err == nil || !strings.Contains(err.Error(), "AUTH_MODE=token") {
		t.Fatalf("Validate() = %v, want an AUTH_MODE=token error", err)
	}
	cfg.authMode = authModeToken
	cfg.authToken = testToken
	if err := cfg.Validate(); err != nil {
		t.Fatalf("Validate() with a token = %v", err)
	}
}

func TestNativeLiveConfigValidation(t *testing.T) {
	tests := []struct {
		name    string
		host    string
		port    int
		portRaw string
		wantErr bool
	}{
		{name: "off", host: "", port: defaultLiveMediaPort},
		{name: "off ignores a bad port", host: "", port: defaultLiveMediaPort, portRaw: "nope"},
		{name: "10/8", host: "10.1.2.3", port: 8555},
		{name: "172.16/12", host: "172.20.0.5", port: 8555},
		{name: "192.168/16", host: "192.168.1.50", port: 8555, portRaw: "8555"},
		{name: "public address", host: "203.0.113.7", port: 8555, wantErr: true},
		{name: "shared address space", host: "100.100.1.1", port: 8555, wantErr: true},
		{name: "loopback", host: "127.0.0.1", port: 8555, wantErr: true},
		{name: "link-local", host: "169.254.1.1", port: 8555, wantErr: true},
		{name: "IPv6 ULA", host: "fd00::1", port: 8555, wantErr: true},
		{name: "IPv4-mapped", host: "::ffff:192.168.1.50", port: 8555, wantErr: true},
		{name: "host name", host: "jetson.local", port: 8555, wantErr: true},
		{name: "host and port", host: "192.168.1.50:8555", port: 8555, wantErr: true},
		{name: "port zero", host: "192.168.1.50", port: 0, portRaw: "0", wantErr: true},
		{name: "port too large", host: "192.168.1.50", port: 70000, portRaw: "70000", wantErr: true},
		{name: "port not a number", host: "192.168.1.50", port: defaultLiveMediaPort, portRaw: "85x5", wantErr: true},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			cfg := newTestConfig(t, "", "")
			cfg.authMode = authModeToken
			cfg.authToken = testToken
			cfg.liveCandidateHost = tc.host
			cfg.liveMediaPort = tc.port
			cfg.liveMediaPortRaw = tc.portRaw
			err := cfg.Validate()
			if (err != nil) != tc.wantErr {
				t.Fatalf("Validate() = %v, wantErr %v", err, tc.wantErr)
			}
			if err == nil && tc.host != "" && !newNativeLiveAPI(cfg).direct() {
				t.Errorf("valid host did not enable direct mode")
			}
		})
	}
}

func TestNativeLiveLoadConfig(t *testing.T) {
	t.Setenv("LIVE_CANDIDATE_HOST", " 192.168.1.50 ")
	t.Setenv("LIVE_WEBRTC_PORT", "18555")
	cfg := loadConfig()
	if cfg.liveCandidateHost != "192.168.1.50" || cfg.liveMediaPort != 18555 || cfg.liveMediaPortRaw != "18555" {
		t.Fatalf("live config = %q %d %q", cfg.liveCandidateHost, cfg.liveMediaPort, cfg.liveMediaPortRaw)
	}
	t.Setenv("LIVE_CANDIDATE_HOST", "")
	t.Setenv("LIVE_WEBRTC_PORT", "")
	cfg = loadConfig()
	if cfg.liveCandidateHost != "" || cfg.liveMediaPort != defaultLiveMediaPort || newNativeLiveAPI(cfg).direct() {
		t.Fatalf("default live config = %q %d", cfg.liveCandidateHost, cfg.liveMediaPort)
	}
}

func TestFilterDirectAnswer(t *testing.T) {
	host := netip.MustParseAddr(testLiveHost)
	tests := []struct {
		name        string
		in          string
		want        string
		kept, dropd int
	}{
		{
			name: "LF input becomes CRLF",
			in:   "v=0\nm=video 9 X 96\na=candidate:1 1 udp 1 192.168.50.20 18555 typ host\n",
			want: "v=0\r\nm=video 9 X 96\r\na=candidate:1 1 udp 1 192.168.50.20 18555 typ host\r\n",
			kept: 1,
		},
		{
			name: "allowed extensions kept",
			in: "a=candidate:1 1 udp 1 192.168.50.20 18555 typ host generation 0 ufrag ab+/ network-id 1 network-cost 10\r\n" +
				"a=candidate:2 1 tcp 1 192.168.50.20 18555 typ host tcptype passive generation 0\r\n",
			want: "a=candidate:1 1 udp 1 192.168.50.20 18555 typ host generation 0 ufrag ab+/ network-id 1 network-cost 10\r\n" +
				"a=candidate:2 1 tcp 1 192.168.50.20 18555 typ host tcptype passive generation 0\r\n",
			kept: 2,
		},
		{
			name: "foreign addresses after typ host dropped",
			in: "a=candidate:1 1 udp 1 192.168.50.20 18555 typ host raddr 203.0.113.7 rport 5000\r\n" +
				"a=candidate:2 1 udp 1 192.168.50.20 18555 typ host extra 203.0.113.99\r\n" +
				"a=candidate:3 1 udp 1 192.168.50.20 18555 typ host generation\r\n" +
				"a=candidate:4 1 udp 1 192.168.50.20 18555 typ host generation 0 generation 1\r\n" +
				"a=candidate:5 1 udp 1 192.168.50.20 18555 typ host ufrag a.b\r\n",
			want: "", dropd: 5,
		},
		{
			name: "tcptype rules",
			in: "a=candidate:1 1 tcp 1 192.168.50.20 18555 typ host\r\n" +
				"a=candidate:2 1 tcp 1 192.168.50.20 18555 typ host tcptype active\r\n" +
				"a=candidate:3 1 udp 1 192.168.50.20 18555 typ host tcptype passive\r\n",
			want: "", dropd: 3,
		},
		{
			name: "port must be written exactly",
			in: "a=candidate:1 1 udp 1 192.168.50.20 +18555 typ host\r\n" +
				"a=candidate:2 1 udp 1 192.168.50.20 018555 typ host\r\n",
			want: "", dropd: 2,
		},
		{
			name: "case and spacing variants dropped",
			in: "A=candidate:1 1 udp 1 192.168.50.20 18555 typ host\r\n" +
				"a=Candidate:2 1 udp 1 192.168.50.20 18555 typ host\r\n" +
				"a=candidate :3 1 udp 1 192.168.50.20 18555 typ host\r\n" +
				"a=candidate:4  1 udp 1 192.168.50.20 18555 typ host\r\n" +
				"a=candidate:5 1 UDP 1 192.168.50.20 18555 typ host\r\n" +
				"a=candidate:6 1 udp 1 192.168.50.20 18555 typ host \r\n",
			want: "", dropd: 6,
		},
		{
			name: "addresses outside candidates rewritten or dropped",
			in: "o=- 3 4 IN IP4 203.0.113.1\r\nc=IN IP4 203.0.113.2\r\na=rtcp:9 IN IP4 203.0.113.3\r\n" +
				"A=RTCP:9 IN IP4 203.0.113.4\r\na=remote-candidates:1 203.0.113.5 9\r\n C=IN IP4 203.0.113.6\r\n" +
				"o=bogus\r\na=rtcp-mux\r\na=rtcp-fb:96 nack\r\na=end-of-candidates\r\na=End-of-candidates\r\n",
			want: "o=- 3 4 IN IP4 0.0.0.0\r\nc=IN IP4 0.0.0.0\r\no=- 0 0 IN IP4 0.0.0.0\r\na=rtcp-mux\r\na=rtcp-fb:96 nack\r\na=end-of-candidates\r\n",
		},
		{
			name: "no trailing line ending",
			in:   "v=0\r\na=candidate:1 1 udp 1 192.168.50.20 18555 typ host",
			want: "v=0\r\na=candidate:1 1 udp 1 192.168.50.20 18555 typ host\r\n",
			kept: 1,
		},
		{
			name: "relay and prflx types dropped",
			in:   "v=0\r\na=candidate:1 1 udp 1 192.168.50.20 18555 typ relay\r\na=candidate:2 1 udp 1 192.168.50.20 18555 typ prflx\r\n",
			want: "v=0\r\n", dropd: 2,
		},
		{
			name: "truncated and odd candidates dropped",
			in:   "v=0\r\na=candidate:1 1 udp 1 192.168.50.20\r\na=candidate:2 1 sctp 1 192.168.50.20 18555 typ host\r\na=candidate:3 1 udp 1 192.168.50.20 18555 type host\r\na=candidate:4 1 udp 1 192.168.050.020 18555 typ host\r\n",
			want: "v=0\r\n", dropd: 4,
		},
		{
			name: "candidate behind a lone CR is filtered, not smuggled",
			in:   "v=0\r\na=x\ra=candidate:1 1 udp 1 203.0.113.7 18555 typ host\r\n",
			want: "v=0\r\na=x\r\n", dropd: 1,
		},
		{
			name: "indented candidates are dropped",
			in:   "v=0\r\n a=candidate:1 1 udp 1 203.0.113.7 18555 typ host\r\n\ta=candidate:2 1 udp 1 192.168.50.20 18555 typ host\r\n",
			want: "v=0\r\n", dropd: 2,
		},
		{
			name: "mDNS name dropped",
			in:   "v=0\r\na=candidate:1 1 udp 1 4b1c5e5a-0000-4000-8000-000000000000.local 18555 typ host\r\n",
			want: "v=0\r\n", dropd: 1,
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			out, kept, dropped := filterDirectAnswer([]byte(tc.in), host, testLivePort)
			if string(out) != tc.want || kept != tc.kept || dropped != tc.dropd {
				t.Errorf("got %q kept=%d dropped=%d, want %q kept=%d dropped=%d", out, kept, dropped, tc.want, tc.kept, tc.dropd)
			}
		})
	}
}

// FuzzFilterDirectAnswer checks what matters whatever go2rtc sends: no lone
// CR; every line that looks like a candidate (any case or spacing) is an
// exactly-formed host candidate on the configured host and port; no
// a=rtcp: or a=remote-candidates line; every c= and o= names 0.0.0.0.
func FuzzFilterDirectAnswer(f *testing.F) {
	f.Add(testAnswer(testLiveHost, "18555"))
	f.Add("v=0\na=candidate:1 1 udp 1 192.168.50.20 18555 typ host\r\n")
	f.Add("a=candidate:\r\na=candidate:1 1 udp 1 ::ffff:192.168.50.20 18555 typ host extra")
	f.Add("a=candidate:1 1 tcp 1 192.168.50.20 18555 typ host tcptype passive generation 0\r\no=x 1 2 IN IP4 1.2.3.4\r\n")
	host := netip.MustParseAddr(testLiveHost)
	f.Fuzz(func(t *testing.T, in string) {
		out, kept, _ := filterDirectAnswer([]byte(in), host, testLivePort)
		if strings.Contains(strings.ReplaceAll(string(out), "\r\n", ""), "\r") {
			t.Fatalf("lone CR in output: %q", out)
		}
		n := 0
		for _, line := range sdpLines(out) {
			key := sdpKey(line)
			switch {
			case strings.HasPrefix(key, "a=candidate"):
				n++
				if !canonicalDirectCandidate(line, host, testLivePort) {
					t.Fatalf("unsafe candidate kept: %q", line)
				}
				f := strings.Split(line, " ")
				if f[4] != testLiveHost || f[5] != "18555" || f[6] != "typ" || f[7] != "host" {
					t.Fatalf("candidate on another address kept: %q", line)
				}
				for _, tok := range f[8:] {
					if tok == "raddr" || tok == "rport" {
						t.Fatalf("related address kept: %q", line)
					}
				}
			case strings.HasPrefix(key, "a=rtcp:"), strings.HasPrefix(key, "a=remote-candidates"):
				t.Fatalf("address line kept: %q", line)
			case strings.HasPrefix(key, "c="), strings.HasPrefix(key, "o="):
				if !strings.HasSuffix(line, "IN IP4 0.0.0.0") || (line[:2] != "c=" && line[:2] != "o=") {
					t.Fatalf("address line not rewritten: %q", line)
				}
			}
		}
		if n != kept {
			t.Fatalf("kept = %d, but %d candidate lines in output", kept, n)
		}
	})
}

func TestNativeLiveWHEPClientCancelled(t *testing.T) {
	release := make(chan struct{})
	up := startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		select {
		case <-release:
		case <-r.Context().Done():
		}
	})
	t.Cleanup(func() { close(release) })
	h := liveTestHandler(t, up, nil)
	ctx, cancel := context.WithCancel(context.Background())
	req := whepRequest(testOffer).WithContext(ctx)
	done := make(chan *httptest.ResponseRecorder)
	go func() {
		w := httptest.NewRecorder()
		h.ServeHTTP(w, req)
		done <- w
	}()
	cancel()
	w := <-done
	if w.Code != http.StatusBadGateway {
		t.Fatalf("status = %d", w.Code)
	}
	if body := decodeMobileError(t, w); body.Error.Code != "upstream_unavailable" {
		t.Errorf("error = %+v", body.Error)
	}
}
