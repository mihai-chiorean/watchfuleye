package main

import (
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
)

// badViewerOffers are offers go2rtc would take as a producer (or that are not
// plainly one received video stream). Every one must be refused on both WHEP
// routes before it reaches go2rtc.
var badViewerOffers = []struct{ name, offer string }{
	{"sendonly video", strings.Replace(testOffer, "a=recvonly", "a=sendonly", 1)},
	{"sendrecv video", strings.Replace(testOffer, "a=recvonly", "a=sendrecv", 1)},
	{"inactive video", strings.Replace(testOffer, "a=recvonly", "a=inactive", 1)},
	{"no direction", strings.Replace(testOffer, "a=recvonly\r\n", "", 1)},
	{"upper-case direction", strings.Replace(testOffer, "a=recvonly", "a=RECVONLY", 1)},
	{"recvonly plus sendonly", strings.Replace(testOffer, "a=recvonly", "a=recvonly\r\na=sendonly", 1)},
	{"session-level direction only", strings.Replace(strings.Replace(testOffer, "a=recvonly\r\n", "", 1), "t=0 0\r\n", "t=0 0\r\na=recvonly\r\n", 1)},
	{"audio only", strings.Replace(testOffer, "m=video 9 UDP/TLS/RTP/SAVPF 96", "m=audio 9 UDP/TLS/RTP/SAVPF 111", 1)},
	{"second video section sending", testOffer + "m=video 9 UDP/TLS/RTP/SAVPF 96\r\na=mid:1\r\na=sendonly\r\n"},
	{"recvonly audio added", testOffer + "m=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=mid:1\r\na=recvonly\r\n"},
	{"look-alike media line", strings.Replace(testOffer, "m=video", "M=video", 1)},
	{"application section", testOffer + "m=application 9 UDP/DTLS/SCTP webrtc-datachannel\r\n"},
}

func TestNativeLiveWHEPRefusesProducerOffers(t *testing.T) {
	for _, tc := range badViewerOffers {
		t.Run(tc.name, func(t *testing.T) {
			fake := &fakeWHEPRelay{}
			up := fake.server(t, answerWith(http.StatusCreated, testAnswer(testLiveHost, "18555"), nil))
			h := liveTestHandler(t, up, nil)
			w := httptest.NewRecorder()
			h.ServeHTTP(w, whepRequest(tc.offer))
			if w.Code != http.StatusUnprocessableEntity {
				t.Fatalf("status = %d, want 422 (%s)", w.Code, w.Body.String())
			}
			if body := decodeMobileError(t, w); body.Error.Code != "validation_failed" || body.Error.Retryable {
				t.Errorf("error = %+v", body.Error)
			}
			if fake.callCount() != 0 {
				t.Errorf("offer reached go2rtc")
			}
		})
	}
}

func TestBrowserWHEPRefusesProducerOffers(t *testing.T) {
	for _, tc := range badViewerOffers {
		t.Run(tc.name, func(t *testing.T) {
			upstream := newFakeGo2RTC(t)
			p := newGo2RTCTestProxy(t, upstream.srv, false)
			req := httptest.NewRequest(http.MethodPost, "/webrtc/api/webrtc?src=camera", strings.NewReader(tc.offer))
			req.Header.Set("Content-Type", "application/sdp")
			w := httptest.NewRecorder()
			p.serveWebRTC(w, req)
			if w.Code != http.StatusUnprocessableEntity {
				t.Fatalf("status = %d, want 422", w.Code)
			}
			if n := len(upstream.requests()); n != 0 {
				t.Errorf("offer reached go2rtc (%d requests)", n)
			}
		})
	}
	// go2rtc's API also takes JSON and form-encoded offers; the proxy forwards
	// only SDP it has checked.
	for _, ct := range []string{"application/json", "application/x-www-form-urlencoded", ""} {
		upstream := newFakeGo2RTC(t)
		p := newGo2RTCTestProxy(t, upstream.srv, false)
		req := httptest.NewRequest(http.MethodPost, "/webrtc/api/webrtc?src=camera", strings.NewReader(`{"type":"offer","sdp":"v=0"}`))
		if ct != "" {
			req.Header.Set("Content-Type", ct)
		}
		w := httptest.NewRecorder()
		p.serveWebRTC(w, req)
		if w.Code != http.StatusUnsupportedMediaType || len(upstream.requests()) != 0 {
			t.Errorf("Content-Type %q: status %d, upstream requests %d", ct, w.Code, len(upstream.requests()))
		}
	}
}

func TestNativeLiveWHEPStripsOfferCandidates(t *testing.T) {
	fake := &fakeWHEPRelay{}
	up := fake.server(t, answerWith(http.StatusCreated, testAnswer(testLiveHost, "18555"), nil))
	h := liveTestHandler(t, up, nil)
	offer := testOffer +
		"a=candidate:1 1 udp 2130706431 172.30.83.4 9000 typ host\r\n" +
		"a=candidate:2 1 udp 1694498815 203.0.113.50 9000 typ srflx raddr 0.0.0.0 rport 0\r\n" +
		"A=Candidate :3 1 udp 1 10.0.0.9 9 typ host\r\n" +
		"a=remote-candidates:1 10.0.0.10 9\r\n" +
		"a=end-of-candidates\r\n"
	w := httptest.NewRecorder()
	h.ServeHTTP(w, whepRequest(offer))
	if w.Code != http.StatusCreated {
		t.Fatalf("status = %d (%s)", w.Code, w.Body.String())
	}
	got := string(fake.lastBody)
	if got != testOffer {
		t.Errorf("upstream offer =\n%q\nwant the offer without candidates\n%q", got, testOffer)
	}
	for _, banned := range []string{"candidate", "172.30.83.4", "203.0.113.50", "10.0.0.9", "10.0.0.10"} {
		if strings.Contains(strings.ToLower(got), banned) {
			t.Errorf("upstream offer still carries %q", banned)
		}
	}
}

// Finding: an access_token in the query was accepted on any method when the
// request carried WebSocket upgrade headers.
func TestQueryTokenRefusedOnUpgradeHeadersWithoutGET(t *testing.T) {
	fake := &fakeWHEPRelay{}
	up := fake.server(t, answerWith(http.StatusCreated, testAnswer(testLiveHost, "18555"), nil))
	h := liveTestHandler(t, up, nil)
	for _, req := range []*http.Request{
		httptest.NewRequest(http.MethodPost, "/api/v1/live/whep?access_token="+testToken, strings.NewReader(testOffer)),
		httptest.NewRequest(http.MethodPut, "/zones/spec.json?access_token="+testToken, strings.NewReader(`{}`)),
	} {
		req.Header.Set("Content-Type", "application/sdp")
		req.Header.Set("Upgrade", "websocket")
		req.Header.Set("Connection", "Upgrade")
		w := httptest.NewRecorder()
		h.ServeHTTP(w, req)
		if w.Code != http.StatusUnauthorized {
			t.Errorf("%s %s with Upgrade headers and a query token = %d, want 401", req.Method, req.URL.Path, w.Code)
		}
	}
	if fake.callCount() != 0 {
		t.Errorf("request reached go2rtc")
	}
	// A real WebSocket upgrade is a GET and still may use the query token.
	req := httptest.NewRequest(http.MethodGet, "/whoami/check?access_token="+testToken, nil)
	req.Header.Set("Upgrade", "websocket")
	req.Header.Set("Connection", "Upgrade")
	w := httptest.NewRecorder()
	h.ServeHTTP(w, req)
	if w.Code != http.StatusNoContent {
		t.Errorf("GET upgrade with query token = %d, want 204", w.Code)
	}
}

// redirectingUpstream answers every request with a 307 to elsewhere, and
// reports whether elsewhere was ever contacted.
func redirectingUpstream(t *testing.T) (*httptest.Server, *atomic.Int32) {
	t.Helper()
	var followed atomic.Int32
	elsewhere := startFakeServer(t, func(w http.ResponseWriter, _ *http.Request) {
		followed.Add(1)
		w.WriteHeader(http.StatusCreated)
	})
	up := startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, elsewhere.URL+r.URL.RequestURI(), http.StatusTemporaryRedirect)
	})
	return up, &followed
}

func TestUpstreamRedirectsAreNotFollowed(t *testing.T) {
	t.Run("native WHEP", func(t *testing.T) {
		up, followed := redirectingUpstream(t)
		h := liveTestHandler(t, up, nil)
		w := httptest.NewRecorder()
		h.ServeHTTP(w, whepRequest(testOffer))
		if w.Code != http.StatusBadGateway || decodeMobileError(t, w).Error.Code != "upstream_rejected" {
			t.Errorf("status %d body %s", w.Code, w.Body.String())
		}
		if followed.Load() != 0 {
			t.Errorf("redirect followed")
		}
	})
	t.Run("clip playback", func(t *testing.T) {
		up, followed := redirectingUpstream(t)
		cfg := newTestConfig(t, "", "")
		cfg.clipPlaybackBase = up.URL
		p := newProxy(cfg)
		w := httptest.NewRecorder()
		p.serveClips(w, httptest.NewRequest(http.MethodGet, "/clips/get?path=camera&start=2026-01-21T12:00:00Z&duration=35s", nil))
		if followed.Load() != 0 {
			t.Errorf("redirect followed (status %d)", w.Code)
		}
	})
	t.Run("camera still", func(t *testing.T) {
		up, followed := redirectingUpstream(t)
		cfg := newTestConfig(t, "", hostPort(up))
		if err := refreshBaseline(cfg, filepath.Join(t.TempDir(), "baseline.jpg")); err == nil {
			t.Errorf("refreshBaseline succeeded through a redirect")
		}
		if followed.Load() != 0 {
			t.Errorf("redirect followed")
		}
	})
}
