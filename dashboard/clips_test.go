package main

import (
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"
)

// TestServeClips_ProxiesGet forwards /clips/get to the mediamtx playback
// upstream, strips the /clips prefix, forwards the query string, and returns the
// clip body to the client.
func TestServeClips_ProxiesGet(t *testing.T) {
	const body = "FAKE-MP4-BYTES"
	upstream := startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/get" {
			t.Errorf("upstream path = %q, want /get (prefix stripped)", r.URL.Path)
		}
		if got := r.URL.Query().Get("path"); got != "camera" {
			t.Errorf("path query = %q, want camera", got)
		}
		if got := r.URL.Query().Get("duration"); got != "35" {
			t.Errorf("duration query = %q, want 35 (normalized for mediamtx)", got)
		}
		w.Header().Set("Content-Type", "video/mp4")
		_, _ = w.Write([]byte(body))
	})

	cfg := newTestConfig(t, "", "")
	cfg.clipPlaybackBase = upstream.URL
	p := newProxy(cfg)

	proxySrv := httptest.NewServer(http.HandlerFunc(p.serveClips))
	defer proxySrv.Close()

	resp, err := http.Get(proxySrv.URL + "/clips/get?path=camera&start=2026-01-21T12:00:00Z&duration=35s")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("got %d, want 200", resp.StatusCode)
	}
	got, _ := io.ReadAll(resp.Body)
	if string(got) != body {
		t.Errorf("body = %q, want %q", got, body)
	}
	if ct := resp.Header.Get("Content-Type"); ct != "video/mp4" {
		t.Errorf("content-type = %q, want video/mp4", ct)
	}
}

// TestServeClips_StripsAccessTokenAndForwardsContentRange verifies the dashboard token
// access_token is not forwarded to mediamtx, and a 206 Content-Range header is
// passed back to the client for video seeking.
func TestServeClips_StripsAccessTokenAndForwardsContentRange(t *testing.T) {
	upstream := startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Query().Get("access_token") != "" {
			t.Errorf("access_token leaked to mediamtx: %q", r.URL.RawQuery)
		}
		if r.URL.Query().Get("path") != "camera" {
			t.Errorf("path not forwarded: %q", r.URL.RawQuery)
		}
		w.Header().Set("Content-Type", "video/mp4")
		w.Header().Set("Content-Range", "bytes 0-1023/4096")
		w.Header().Set("Accept-Ranges", "bytes")
		w.WriteHeader(http.StatusPartialContent)
		_, _ = w.Write([]byte("partial"))
	})

	cfg := newTestConfig(t, "", "")
	cfg.clipPlaybackBase = upstream.URL
	p := newProxy(cfg)
	proxySrv := httptest.NewServer(http.HandlerFunc(p.serveClips))
	defer proxySrv.Close()

	req, _ := http.NewRequest(http.MethodGet, proxySrv.URL+"/clips/get?path=camera&start=2026-01-21T12:00:00Z&duration=35s&access_token=secret", nil)
	req.Header.Set("Range", "bytes=0-1023")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusPartialContent {
		t.Fatalf("got %d, want 206", resp.StatusCode)
	}
	if cr := resp.Header.Get("Content-Range"); cr != "bytes 0-1023/4096" {
		t.Errorf("Content-Range = %q, not forwarded", cr)
	}
}

// TestServeClips_ProxiesList forwards /clips/list.
func TestServeClips_ProxiesList(t *testing.T) {
	upstream := startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/list" {
			t.Errorf("upstream path = %q, want /list", r.URL.Path)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`[{"start":"2026-01-21T12:00:00Z","duration":60}]`))
	})

	cfg := newTestConfig(t, "", "")
	cfg.clipPlaybackBase = upstream.URL
	p := newProxy(cfg)

	proxySrv := httptest.NewServer(http.HandlerFunc(p.serveClips))
	defer proxySrv.Close()

	resp, err := http.Get(proxySrv.URL + "/clips/list?path=camera")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("got %d, want 200", resp.StatusCode)
	}
}

func TestServeClips_Rejects(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	cfg.clipPlaybackBase = "http://127.0.0.1:1" // never dialled — rejected before upstream
	p := newProxy(cfg)

	tests := []struct {
		name   string
		method string
		target string
		want   int
	}{
		{"post_rejected", http.MethodPost, "/clips/get?path=camera", http.StatusMethodNotAllowed},
		{"unknown_endpoint", http.MethodGet, "/clips/segments?path=camera", http.StatusNotFound},
		{"missing_path", http.MethodGet, "/clips/get", http.StatusBadRequest},
		{"traversal_path", http.MethodGet, "/clips/get?path=../../etc&start=2026-01-21T12:00:00Z&duration=35s", http.StatusBadRequest},
		{"empty_path", http.MethodGet, "/clips/get?path=", http.StatusBadRequest},
		{"missing_start", http.MethodGet, "/clips/get?path=camera&duration=35s", http.StatusBadRequest},
		{"bad_start", http.MethodGet, "/clips/get?path=camera&start=notatime&duration=35s", http.StatusBadRequest},
		{"missing_duration", http.MethodGet, "/clips/get?path=camera&start=2026-01-21T12:00:00Z", http.StatusBadRequest},
		{"zero_duration", http.MethodGet, "/clips/get?path=camera&start=2026-01-21T12:00:00Z&duration=0s", http.StatusBadRequest},
		{"over_cap_duration", http.MethodGet, "/clips/get?path=camera&start=2026-01-21T12:00:00Z&duration=20m", http.StatusBadRequest},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			req := httptest.NewRequest(tc.method, tc.target, nil)
			w := httptest.NewRecorder()
			p.serveClips(w, req)
			if w.Code != tc.want {
				t.Errorf("%s %s: got %d, want %d", tc.method, tc.target, w.Code, tc.want)
			}
		})
	}
}

// TestClipPlaybackBaseDerivation verifies the recorder upstream comes from
// RECORDER_URL with any trailing slash trimmed.
func TestClipPlaybackBaseDerivation(t *testing.T) {
	t.Setenv("RECORDER_URL", "")
	if got, want := loadConfig().clipPlaybackBase, defaultRecorderURL; got != want {
		t.Fatalf("default clip base = %q, want %q", got, want)
	}
	t.Setenv("RECORDER_URL", "http://recorder:9996/")
	if got, want := loadConfig().clipPlaybackBase, "http://recorder:9996"; got != want {
		t.Fatalf("override clip base = %q, want %q (trailing slash trimmed)", got, want)
	}
}

// TestServePinnedClip_ProxiesToNotifier forwards /clips/pinned/<id>.mp4 to the
// notifier's pinned base, decoding the event_id and re-encoding it for the
// upstream path segment. The full clip body is returned to the client.
func TestServePinnedClip_ProxiesToNotifier(t *testing.T) {
	const body = "FASTSTART-MP4-BYTES"
	const eventID = "camera:camera/person#at-bike-123"
	upstream := startFakeServer(t, func(w http.ResponseWriter, r *http.Request) {
		// The notifier route is /api/events/pinned/<event_id>; the id arrives
		// percent-encoded in the path and Go decodes r.URL.Path for us.
		if got, want := r.URL.Path, "/api/events/pinned/"+eventID; got != want {
			t.Errorf("upstream path = %q, want %q", got, want)
		}
		w.Header().Set("Content-Type", "video/mp4")
		_, _ = w.Write([]byte(body))
	})

	cfg := newTestConfig(t, "", "")
	cfg.notifierPinnedBase = upstream.URL + "/api/events/pinned/"
	p := newProxy(cfg)
	proxySrv := httptest.NewServer(http.HandlerFunc(p.servePinnedClip))
	defer proxySrv.Close()

	resp, err := http.Get(proxySrv.URL + "/clips/pinned/" + url.PathEscape(eventID) + ".mp4")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("got %d, want 200", resp.StatusCode)
	}
	got, _ := io.ReadAll(resp.Body)
	if string(got) != body {
		t.Errorf("body = %q, want %q", got, body)
	}
	if ct := resp.Header.Get("Content-Type"); ct != "video/mp4" {
		t.Errorf("content-type = %q, want video/mp4", ct)
	}
}

// TestServePinnedClip_Rejects covers method, config-absence, and sanitization.
func TestServePinnedClip_Rejects(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	cfg.notifierPinnedBase = "http://127.0.0.1:1/api/events/pinned/" // never dialled
	p := newProxy(cfg)

	tests := []struct {
		name   string
		method string
		target string
		want   int
	}{
		{"post_rejected", http.MethodPost, "/clips/pinned/abc.mp4", http.StatusMethodNotAllowed},
		{"traversal_dotdot", http.MethodGet, "/clips/pinned/" + url.PathEscape("../../etc/passwd") + ".mp4", http.StatusBadRequest},
		{"empty_id", http.MethodGet, "/clips/pinned/.mp4", http.StatusBadRequest},
		{"bad_chars", http.MethodGet, "/clips/pinned/" + url.PathEscape("a b!c") + ".mp4", http.StatusBadRequest},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			req := httptest.NewRequest(tc.method, tc.target, nil)
			w := httptest.NewRecorder()
			p.servePinnedClip(w, req)
			if w.Code != tc.want {
				t.Errorf("%s %s: got %d, want %d", tc.method, tc.target, w.Code, tc.want)
			}
		})
	}

	// With no pinned base configured, the route is a clean 503.
	cfg2 := newTestConfig(t, "", "")
	cfg2.notifierPinnedBase = ""
	p2 := newProxy(cfg2)
	req := httptest.NewRequest(http.MethodGet, "/clips/pinned/abc.mp4", nil)
	w := httptest.NewRecorder()
	p2.servePinnedClip(w, req)
	if w.Code != http.StatusServiceUnavailable {
		t.Errorf("no pinned base: got %d, want 503", w.Code)
	}
}

// TestPinnedBaseDerivation verifies the pinned base is derived from NOTIFIER_URL.
func TestPinnedBaseDerivation(t *testing.T) {
	t.Setenv("NOTIFIER_URL", "http://notifier:9093")
	got := loadConfig().notifierPinnedBase
	if want := "http://notifier:9093/api/events/pinned/"; got != want {
		t.Fatalf("pinned base = %q, want %q", got, want)
	}
}
