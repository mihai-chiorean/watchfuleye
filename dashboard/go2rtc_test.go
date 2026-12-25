package main

import (
	"bufio"
	"encoding/base64"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

const (
	testGo2RTCUser = "bff"
	testGo2RTCPass = "test-go2rtc-api-password"
	// fakeCameraURL stands in for the credentialed source go2rtc reports on
	// /api/streams and /api/config. No blocked request may ever return it.
	fakeCameraURL = "rtsp://camuser:campass@192.0.2.10:554/stream1"
)

func wantGo2RTCAuth() string {
	return "Basic " + base64.StdEncoding.EncodeToString([]byte(testGo2RTCUser+":"+testGo2RTCPass))
}

type recordedRequest struct {
	method, path, rawQuery, authorization, cookie string
}

// fakeGo2RTC answers every path like an unauthenticated go2rtc would: the admin
// endpoints leak fakeCameraURL. It records what reached it.
type fakeGo2RTC struct {
	mu   sync.Mutex
	reqs []recordedRequest
	srv  *httptest.Server
	// status, when non-zero, overrides the response status.
	status int
}

func newFakeGo2RTC(t *testing.T) *fakeGo2RTC {
	t.Helper()
	f := &fakeGo2RTC{}
	f.srv = startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		f.reqs = append(f.reqs, recordedRequest{r.Method, r.URL.Path, r.URL.RawQuery, r.Header.Get("Authorization"), r.Header.Get("Cookie")})
		status := f.status
		f.mu.Unlock()
		if status != 0 {
			w.Header().Set("Www-Authenticate", `Basic realm="go2rtc"`)
			w.WriteHeader(status)
			return
		}
		switch r.URL.Path {
		case "/api/webrtc":
			w.Header().Set("Content-Type", "application/sdp")
			w.WriteHeader(http.StatusCreated)
			fmt.Fprint(w, "v=0\r\n")
		default:
			fmt.Fprintf(w, `{"camera":{"producers":[{"url":%q}]}}`, fakeCameraURL)
		}
	})
	return f
}

func (f *fakeGo2RTC) requests() []recordedRequest {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]recordedRequest(nil), f.reqs...)
}

func newGo2RTCTestProxy(t *testing.T, upstream *httptest.Server, withCreds bool) *proxy {
	t.Helper()
	cfg := newTestConfig(t, "", hostPort(upstream))
	if withCreds {
		cfg.go2rtcAPIUsername = testGo2RTCUser
		cfg.go2rtcAPIPassword = testGo2RTCPass
	}
	return newProxy(cfg)
}

func TestServeWebRTC_BlocksNonLiveGo2RTCEndpoints(t *testing.T) {
	cases := []struct {
		name, method, target string
		upgrade              bool
		want                 int
	}{
		{"streams list", http.MethodGet, "/webrtc/api/streams", false, http.StatusNotFound},
		{"streams with src", http.MethodGet, "/webrtc/api/streams?src=camera", false, http.StatusNotFound},
		{"streams dot", http.MethodGet, "/webrtc/api/streams.dot", false, http.StatusNotFound},
		{"config read", http.MethodGet, "/webrtc/api/config", false, http.StatusNotFound},
		{"config write", http.MethodPost, "/webrtc/api/config", false, http.StatusNotFound},
		{"log", http.MethodGet, "/webrtc/api/log", false, http.StatusNotFound},
		{"exit", http.MethodPost, "/webrtc/api/exit", false, http.StatusNotFound},
		{"restart", http.MethodPost, "/webrtc/api/restart", false, http.StatusNotFound},
		{"api root", http.MethodGet, "/webrtc/api", false, http.StatusNotFound},
		{"web ui root", http.MethodGet, "/webrtc/", false, http.StatusNotFound},
		{"web ui page", http.MethodGet, "/webrtc/stream.html?src=camera", false, http.StatusNotFound},
		{"schemes", http.MethodGet, "/webrtc/api/schemes", false, http.StatusNotFound},
		{"preload", http.MethodPut, "/webrtc/api/preload?src=camera", false, http.StatusNotFound},
		{"frame snapshot", http.MethodGet, "/webrtc/api/frame.jpeg?src=camera", false, http.StatusNotFound},
		{"mp4 stream", http.MethodGet, "/webrtc/api/stream.mp4?src=camera", false, http.StatusNotFound},
		{"ws on admin path", http.MethodGet, "/webrtc/api/streams", true, http.StatusNotFound},
		{"encoded path", http.MethodGet, "/webrtc/api%2Fstreams", false, http.StatusNotFound},
		{"whep wrong method", http.MethodGet, "/webrtc/api/webrtc?src=camera", false, http.StatusMethodNotAllowed},
		{"whep delete", http.MethodDelete, "/webrtc/api/webrtc?src=camera", false, http.StatusMethodNotAllowed},
		{"whep no src", http.MethodPost, "/webrtc/api/webrtc", false, http.StatusBadRequest},
		{"whep dst publish", http.MethodPost, "/webrtc/api/webrtc?dst=relayed", false, http.StatusBadRequest},
		{"whep url src", http.MethodPost, "/webrtc/api/webrtc?src=" + "rtsp%3A%2F%2F192.0.2.99%2Fx", false, http.StatusBadRequest},
		{"whep two src", http.MethodPost, "/webrtc/api/webrtc?src=camera&src=camera", false, http.StatusBadRequest},
		{"whep unknown stream", http.MethodPost, "/webrtc/api/webrtc?src=overlay", false, http.StatusBadRequest},
		{"whep bad query", http.MethodPost, "/webrtc/api/webrtc?src=%zz", false, http.StatusBadRequest},
		{"ws without upgrade", http.MethodGet, "/webrtc/api/ws?src=camera", false, http.StatusBadRequest},
		{"hls unknown stream", http.MethodGet, "/webrtc/api/stream.m3u8?src=other", false, http.StatusBadRequest},
		{"hls bad session", http.MethodGet, "/webrtc/api/hls/segment.ts?id=../../api/streams", false, http.StatusBadRequest},
		{"hls upgrade", http.MethodGet, "/webrtc/api/stream.m3u8?src=camera", true, http.StatusBadRequest},
	}
	upstream := newFakeGo2RTC(t)
	p := newGo2RTCTestProxy(t, upstream.srv, true)
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			req := httptest.NewRequest(tc.method, tc.target, nil)
			if tc.upgrade {
				req.Header.Set("Upgrade", "websocket")
				req.Header.Set("Connection", "Upgrade")
			}
			rec := httptest.NewRecorder()
			p.serveWebRTC(rec, req)
			if rec.Code != tc.want {
				t.Fatalf("%s %s: got %d, want %d", tc.method, tc.target, rec.Code, tc.want)
			}
			if strings.Contains(rec.Body.String(), "rtsp://") {
				t.Fatalf("blocked request leaked an RTSP URL")
			}
		})
	}
	if got := upstream.requests(); len(got) != 0 {
		t.Fatalf("blocked requests reached go2rtc: %+v", got)
	}
}

func TestServeWebRTC_MethodNotAllowedListsAllow(t *testing.T) {
	upstream := newFakeGo2RTC(t)
	p := newGo2RTCTestProxy(t, upstream.srv, true)
	rec := httptest.NewRecorder()
	p.serveWebRTC(rec, httptest.NewRequest(http.MethodPut, "/webrtc/api/stream.m3u8?src=camera", nil))
	if rec.Code != http.StatusMethodNotAllowed || rec.Header().Get("Allow") != "GET, HEAD" {
		t.Fatalf("got %d Allow=%q, want 405 Allow=\"GET, HEAD\"", rec.Code, rec.Header().Get("Allow"))
	}
}

func TestServeWebRTC_ForwardsLiveEndpointsWithBFFCredentials(t *testing.T) {
	cases := []struct {
		name, method, target, wantPath, wantQuery string
		wantStatus                                int
	}{
		{"whep offer", http.MethodPost, "/webrtc/api/webrtc?src=camera", "/api/webrtc", "src=camera", http.StatusCreated},
		{"whep drops extras", http.MethodPost, "/webrtc/api/webrtc?src=camera&dst=relayed&access_token=tok", "/api/webrtc", "src=camera", http.StatusCreated},
		{"hls master", http.MethodGet, "/webrtc/api/stream.m3u8?src=camera&access_token=tok", "/api/stream.m3u8", "src=camera", http.StatusOK},
		{"hls playlist", http.MethodGet, "/webrtc/api/hls/playlist.m3u8?id=AbC123xy", "/api/hls/playlist.m3u8", "id=AbC123xy", http.StatusOK},
		{"hls ts segment", http.MethodGet, "/webrtc/api/hls/segment.ts?id=AbC123xy", "/api/hls/segment.ts", "id=AbC123xy", http.StatusOK},
		{"hls init", http.MethodHead, "/webrtc/api/hls/init.mp4?id=AbC123xy", "/api/hls/init.mp4", "id=AbC123xy", http.StatusOK},
		{"hls m4s segment", http.MethodGet, "/webrtc/api/hls/segment.m4s?id=AbC123xy", "/api/hls/segment.m4s", "id=AbC123xy", http.StatusOK},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			upstream := newFakeGo2RTC(t)
			p := newGo2RTCTestProxy(t, upstream.srv, true)
			req := httptest.NewRequest(tc.method, tc.target, strings.NewReader(testOffer))
			req.Header.Set("Content-Type", "application/sdp")
			req.Header.Set("Authorization", "Bearer viewer-dashboard-token")
			req.Header.Set("Cookie", "session=viewer")
			rec := httptest.NewRecorder()
			p.serveWebRTC(rec, req)
			if rec.Code != tc.wantStatus {
				t.Fatalf("got %d, want %d", rec.Code, tc.wantStatus)
			}
			got := upstream.requests()
			if len(got) != 1 {
				t.Fatalf("upstream saw %d requests, want 1", len(got))
			}
			r := got[0]
			if r.method != tc.method || r.path != tc.wantPath || r.rawQuery != tc.wantQuery {
				t.Errorf("upstream got %s %s?%s, want %s %s?%s", r.method, r.path, r.rawQuery, tc.method, tc.wantPath, tc.wantQuery)
			}
			if r.authorization != wantGo2RTCAuth() {
				t.Errorf("upstream Authorization is not the BFF's go2rtc credential")
			}
			if r.cookie != "" {
				t.Errorf("viewer cookie forwarded to go2rtc")
			}
		})
	}
}

func TestServeWebRTC_NoCredentialsConfiguredSendsNoAuthorization(t *testing.T) {
	upstream := newFakeGo2RTC(t)
	p := newGo2RTCTestProxy(t, upstream.srv, false)
	req := httptest.NewRequest(http.MethodPost, "/webrtc/api/webrtc?src=camera", strings.NewReader(testOffer))
	req.Header.Set("Content-Type", "application/sdp")
	req.Header.Set("Authorization", "Bearer viewer-dashboard-token")
	p.serveWebRTC(httptest.NewRecorder(), req)
	got := upstream.requests()
	if len(got) != 1 || got[0].authorization != "" {
		t.Fatalf("want one upstream request without Authorization, got %+v", got)
	}
}

func TestServeWebRTC_UpstreamUnauthorizedBecomesBadGateway(t *testing.T) {
	upstream := newFakeGo2RTC(t)
	upstream.status = http.StatusUnauthorized
	p := newGo2RTCTestProxy(t, upstream.srv, true)
	rec := httptest.NewRecorder()
	p.serveWebRTC(rec, httptest.NewRequest(http.MethodGet, "/webrtc/api/stream.m3u8?src=camera", nil))
	if rec.Code != http.StatusBadGateway {
		t.Fatalf("got %d, want 502", rec.Code)
	}
	if v := rec.Header().Get("Www-Authenticate"); v != "" {
		t.Fatalf("go2rtc Basic challenge forwarded to the viewer: %q", v)
	}
}

// Through the full mux (auth middleware, network allowlist ordering) the
// credential-bearing endpoint must still be unreachable.
func TestBuildMux_Go2RTCStreamsBlocked(t *testing.T) {
	upstream := newFakeGo2RTC(t)
	cfg := newTestConfig(t, "", hostPort(upstream.srv))
	cfg.go2rtcAPIUsername, cfg.go2rtcAPIPassword = testGo2RTCUser, testGo2RTCPass
	srv := httptest.NewServer(recoverMiddleware(buildMux(cfg, newAuthMiddleware(cfg))))
	defer srv.Close()

	for _, path := range []string{"/webrtc/api/streams", "/webrtc/api/config", "/webrtc/api/streams?src=camera", "/webrtc/"} {
		resp, err := http.Get(srv.URL + path)
		if err != nil {
			t.Fatal(err)
		}
		body, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		if resp.StatusCode != http.StatusNotFound || strings.Contains(string(body), "rtsp://") {
			t.Fatalf("GET %s: got %d (leak=%v), want 404 without RTSP URL", path, resp.StatusCode, strings.Contains(string(body), "rtsp://"))
		}
	}
	if got := upstream.requests(); len(got) != 0 {
		t.Fatalf("blocked requests reached go2rtc: %+v", got)
	}
}

// captureWSHandshake runs a raw TCP go2rtc stand-in that records the upgrade
// request head and answers 101.
func captureWSHandshake(t *testing.T) (*net.TCPAddr, <-chan string, *atomic.Int32) {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })
	heads := make(chan string, 1)
	var conns atomic.Int32
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			conns.Add(1)
			go func(conn net.Conn) {
				defer conn.Close()
				br := bufio.NewReader(conn)
				var head strings.Builder
				for {
					line, err := br.ReadString('\n')
					if err != nil {
						return
					}
					head.WriteString(line)
					if line == "\r\n" {
						break
					}
				}
				heads <- head.String()
				io.WriteString(conn, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n") //nolint:errcheck
				io.Copy(io.Discard, conn)                                                                                     //nolint:errcheck
			}(conn)
		}
	}()
	return ln.Addr().(*net.TCPAddr), heads, &conns
}

func dialWS(t *testing.T, srv *httptest.Server, target string) string {
	t.Helper()
	addr := strings.TrimPrefix(srv.URL, "http://")
	conn, err := net.DialTimeout("tcp", addr, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	fmt.Fprintf(conn, "GET %s HTTP/1.1\r\nHost: %s\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"+
		"Authorization: Bearer viewer-dashboard-token\r\nCookie: session=viewer\r\n"+
		"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n", target, addr)
	conn.SetReadDeadline(time.Now().Add(3 * time.Second)) //nolint:errcheck
	status, _ := bufio.NewReader(conn).ReadString('\n')
	return status
}

func TestServeWebRTC_WSTunnelInjectsCredentialsAndFiltersQuery(t *testing.T) {
	upAddr, heads, _ := captureWSHandshake(t)
	cfg := newTestConfig(t, "", upAddr.String())
	cfg.go2rtcHost = upAddr.IP.String()
	cfg.webrtcWSPort = upAddr.Port
	cfg.go2rtcAPIUsername, cfg.go2rtcAPIPassword = testGo2RTCUser, testGo2RTCPass
	p := newProxy(cfg)
	srv := httptest.NewServer(http.HandlerFunc(p.serveWebRTC))
	defer srv.Close()

	if status := dialWS(t, srv, "/webrtc/api/ws?src=camera&access_token=viewer-token&dst=relayed"); !strings.Contains(status, "101") {
		t.Fatalf("client status %q, want 101", status)
	}
	var head string
	select {
	case head = <-heads:
	case <-time.After(3 * time.Second):
		t.Fatal("upstream never saw the handshake")
	}
	if !strings.HasPrefix(head, "GET /api/ws?src=camera HTTP/1.1\r\n") {
		t.Errorf("upstream request line: %q", strings.SplitN(head, "\r\n", 2)[0])
	}
	if !strings.Contains(head, "Authorization: "+wantGo2RTCAuth()+"\r\n") {
		t.Errorf("upstream handshake lacks the BFF go2rtc credential")
	}
	for _, leaked := range []string{"viewer-dashboard-token", "viewer-token", "session=viewer"} {
		if strings.Contains(head, leaked) {
			t.Errorf("viewer credential %q forwarded to go2rtc", leaked)
		}
	}
}

func TestServeWebRTC_WSOnBlockedPathNeverDialsUpstream(t *testing.T) {
	upAddr, _, conns := captureWSHandshake(t)
	cfg := newTestConfig(t, "", upAddr.String())
	cfg.go2rtcHost = upAddr.IP.String()
	cfg.webrtcWSPort = upAddr.Port
	p := newProxy(cfg)
	srv := httptest.NewServer(http.HandlerFunc(p.serveWebRTC))
	defer srv.Close()

	for _, target := range []string{"/webrtc/api/streams", "/webrtc/api/ws?src=rtsp%3A%2F%2F192.0.2.99%2Fx", "/webrtc/api/ws"} {
		if status := dialWS(t, srv, target); strings.Contains(status, "101") {
			t.Fatalf("%s: tunnel opened (%q)", target, status)
		}
	}
	if n := conns.Load(); n != 0 {
		t.Fatalf("blocked WS requests opened %d upstream connections", n)
	}
}

func TestServeDetector_WSTunnelDropsViewerCredentials(t *testing.T) {
	upAddr, heads, _ := captureWSHandshake(t)
	cfg := newTestConfig(t, upAddr.String(), "")
	cfg.detectorHost = upAddr.IP.String()
	cfg.detectorWSPort = upAddr.Port
	cfg.go2rtcAPIUsername, cfg.go2rtcAPIPassword = testGo2RTCUser, testGo2RTCPass
	p := newProxy(cfg)
	srv := httptest.NewServer(http.HandlerFunc(p.serveDetector))
	defer srv.Close()

	if status := dialWS(t, srv, "/detector/ws?x=1&access_token=viewer-token"); !strings.Contains(status, "101") {
		t.Fatalf("client status %q, want 101", status)
	}
	head := <-heads
	if !strings.HasPrefix(head, "GET /ws?x=1 HTTP/1.1\r\n") {
		t.Errorf("upstream request line: %q", strings.SplitN(head, "\r\n", 2)[0])
	}
	for _, leaked := range []string{"Authorization", "viewer-token", "session=viewer"} {
		if strings.Contains(head, leaked) {
			t.Errorf("%q forwarded to the detector", leaked)
		}
	}
}

func TestRefreshBaseline_SendsGo2RTCCredentials(t *testing.T) {
	var gotAuth atomic.Value
	upstream := startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		gotAuth.Store(r.Header.Get("Authorization"))
		w.WriteHeader(http.StatusUnauthorized)
	})
	cfg := newTestConfig(t, "", hostPort(upstream))
	cfg.go2rtcAPIUsername, cfg.go2rtcAPIPassword = testGo2RTCUser, testGo2RTCPass
	err := refreshBaseline(cfg, filepath.Join(t.TempDir(), "baseline.jpg"))
	if err == nil || strings.Contains(err.Error(), testGo2RTCPass) {
		t.Fatalf("want a non-leaking error for a 401, got %v", err)
	}
	if gotAuth.Load() != wantGo2RTCAuth() {
		t.Fatal("baseline refresh did not authenticate to go2rtc")
	}
}

func TestValidateGo2RTCCredentials(t *testing.T) {
	cases := []struct {
		name, user, pass string
		ok               bool
	}{
		{"both empty", "", "", true},
		{"valid pair", "bff", "0123456789abcdef", true},
		{"user only", "bff", "", false},
		{"password only", "", "0123456789abcdef", false},
		{"short password", "bff", "short", false},
		{"colon in user", "b:ff", "0123456789abcdef", false},
		{"unsafe password", "bff", "0123456789abcdef|&", false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			cfg := newTestConfig(t, "", "")
			cfg.go2rtcAPIUsername, cfg.go2rtcAPIPassword = tc.user, tc.pass
			err := cfg.Validate()
			if (err == nil) != tc.ok {
				t.Fatalf("Validate() = %v, want ok=%v", err, tc.ok)
			}
			if err != nil && tc.pass != "" && strings.Contains(err.Error(), tc.pass) {
				t.Fatal("validation error echoes the password")
			}
		})
	}
}

func TestLoadConfig_Go2RTCCredentialsFromEnv(t *testing.T) {
	t.Setenv("GO2RTC_API_USERNAME", testGo2RTCUser)
	t.Setenv("GO2RTC_API_PASSWORD", testGo2RTCPass)
	cfg := loadConfig()
	if cfg.go2rtcAuthorization() != wantGo2RTCAuth() {
		t.Fatal("loadConfig did not read GO2RTC_API_USERNAME/GO2RTC_API_PASSWORD")
	}
}
