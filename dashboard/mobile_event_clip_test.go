package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestMobileEventClipServesPinnedArtifactWithoutExposingLocator(t *testing.T) {
	item := mobileClipSourceFixture()
	item.Event.Metadata["clip.pinned"] = "true"
	item.Event.Metadata["clip.pinned_path"] = "/data/events/private.mp4"
	mp4 := mobileClipTestMP4()
	var pinnedCalls atomic.Int64
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case strings.HasPrefix(r.URL.Path, "/source/"):
			assertMobileClipSourceRequest(t, r, item.EventKey)
			_ = json.NewEncoder(w).Encode(mobileSourceDetail{Schema: mobileSourceDetailSchema, Event: item, Context: []mobileSourceItem{}})
		case r.URL.Path == "/pinned/event-1":
			pinnedCalls.Add(1)
			if r.Header.Get("Authorization") != "" || r.URL.RawQuery != "" {
				t.Fatalf("pinned request leaked client/source state: headers=%v query=%q", r.Header, r.URL.RawQuery)
			}
			w.Header().Set("Content-Type", "video/mp4")
			_, _ = w.Write(mp4)
		default:
			t.Fatalf("unexpected upstream request %s?%s", r.URL.Path, r.URL.RawQuery)
		}
	}))
	defer upstream.Close()
	api := newMobileClipTestAPI(upstream.URL)

	recorder := serveMobileClipRequest(api, item.EventKey, nil)
	if recorder.Code != http.StatusOK || pinnedCalls.Load() != 1 {
		t.Fatalf("status=%d pinned_calls=%d body=%s", recorder.Code, pinnedCalls.Load(), recorder.Body.String())
	}
	if got := recorder.Header().Get("Content-Type"); got != "video/mp4" {
		t.Fatalf("Content-Type=%q", got)
	}
	if got := recorder.Body.Bytes(); string(got) != string(mp4) {
		t.Fatalf("body mismatch: %x", got)
	}
	if containsAny(recorder.Body.String(), upstream.URL, "/data/events", "clip.pinned_path") {
		t.Fatalf("response exposed an upstream locator: %q", recorder.Body.String())
	}
}

func TestMobileEventClipFallsBackToAuthoritativeVirtualRange(t *testing.T) {
	item := mobileClipSourceFixture()
	item.Event.Metadata["clip.pinned"] = "true"
	mp4 := mobileClipTestMP4()
	var playbackCalls atomic.Int64
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case strings.HasPrefix(r.URL.Path, "/source/"):
			assertMobileClipSourceRequest(t, r, item.EventKey)
			_ = json.NewEncoder(w).Encode(mobileSourceDetail{Schema: mobileSourceDetailSchema, Event: item, Context: []mobileSourceItem{}})
		case r.URL.Path == "/pinned/event-1":
			http.NotFound(w, r)
		case r.URL.Path == "/get":
			playbackCalls.Add(1)
			if got := r.URL.Query().Get("path"); got != "camera" {
				t.Fatalf("path=%q", got)
			}
			if got := r.URL.Query().Get("start"); got != "2026-01-04T19:59:30Z" {
				t.Fatalf("start=%q", got)
			}
			if got := r.URL.Query().Get("duration"); got != "75" {
				t.Fatalf("duration=%q", got)
			}
			w.Header().Set("Content-Type", "video/mp4")
			_, _ = w.Write(mp4)
		default:
			t.Fatalf("unexpected upstream request %s", r.URL.Path)
		}
	}))
	defer upstream.Close()
	api := newMobileClipTestAPI(upstream.URL)

	recorder := serveMobileClipRequest(api, item.EventKey, nil)
	if recorder.Code != http.StatusOK || playbackCalls.Load() != 1 {
		t.Fatalf("status=%d playback_calls=%d body=%s", recorder.Code, playbackCalls.Load(), recorder.Body.String())
	}
}

func TestMobileEventClipRejectsGapMissingAndClientRange(t *testing.T) {
	for _, test := range []struct {
		name     string
		metadata map[string]string
		target   string
		want     int
		code     string
	}{
		{name: "gap", metadata: map[string]string{"clip.gap": "true", "clip.t1": "2026-01-04T19:59:30Z", "clip.t2": "2026-01-04T20:00:45Z"}, target: "/clip", want: http.StatusNotFound, code: "clip_unavailable"},
		{name: "missing", metadata: map[string]string{}, target: "/clip", want: http.StatusNotFound, code: "clip_unavailable"},
		{name: "client range", metadata: map[string]string{"clip.t1": "2026-01-04T19:59:30Z", "clip.t2": "2026-01-04T20:00:45Z"}, target: "/clip?start=2020-01-01T00:00:00Z&duration=999", want: http.StatusBadRequest, code: "validation_failed"},
	} {
		t.Run(test.name, func(t *testing.T) {
			item := mobileClipSourceFixture()
			item.Event.Metadata = test.metadata
			var mediaCalls atomic.Int64
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if strings.HasPrefix(r.URL.Path, "/source/") {
					_ = json.NewEncoder(w).Encode(mobileSourceDetail{Schema: mobileSourceDetailSchema, Event: item, Context: []mobileSourceItem{}})
					return
				}
				mediaCalls.Add(1)
			}))
			defer upstream.Close()
			api := newMobileClipTestAPI(upstream.URL)
			request := httptest.NewRequest(http.MethodGet, "/api/v1/events/"+item.EventKey+test.target, nil)
			request.SetPathValue("event_key", item.EventKey)
			recorder := httptest.NewRecorder()
			api.serveEventClip(recorder, request)
			if recorder.Code != test.want || mediaCalls.Load() != 0 {
				t.Fatalf("status=%d media_calls=%d body=%s", recorder.Code, mediaCalls.Load(), recorder.Body.String())
			}
			assertMobileAPIError(t, recorder.Body.Bytes(), test.code)
		})
	}
}

func TestMobileEventClipReportsPendingAndRecorderDown(t *testing.T) {
	for _, test := range []struct {
		name       string
		end        string
		mediaCode  int
		wantStatus int
		wantCode   string
	}{
		{name: "pending future range", end: "2026-01-04T21:00:30Z", mediaCode: http.StatusOK, wantStatus: http.StatusConflict, wantCode: "clip_pending"},
		{name: "recorder down", end: "2026-01-04T20:00:45Z", mediaCode: http.StatusServiceUnavailable, wantStatus: http.StatusServiceUnavailable, wantCode: "clip_upstream_unavailable"},
	} {
		t.Run(test.name, func(t *testing.T) {
			item := mobileClipSourceFixture()
			item.Event.Metadata["clip.t2"] = test.end
			if test.name == "pending future range" {
				item.Event.Metadata["clip.t1"] = "2026-01-04T20:59:30Z"
			}
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if strings.HasPrefix(r.URL.Path, "/source/") {
					_ = json.NewEncoder(w).Encode(mobileSourceDetail{Schema: mobileSourceDetailSchema, Event: item, Context: []mobileSourceItem{}})
					return
				}
				w.WriteHeader(test.mediaCode)
			}))
			defer upstream.Close()
			api := newMobileClipTestAPI(upstream.URL)
			recorder := serveMobileClipRequest(api, item.EventKey, nil)
			if recorder.Code != test.wantStatus {
				t.Fatalf("status=%d body=%s", recorder.Code, recorder.Body.String())
			}
			assertMobileAPIError(t, recorder.Body.Bytes(), test.wantCode)
		})
	}
}

func TestMobileEventClipRejectsOversizeInvalidContentAndRedirect(t *testing.T) {
	for _, test := range []struct {
		name        string
		contentType string
		body        []byte
		redirect    bool
	}{
		{name: "oversize", contentType: "video/mp4", body: mobileClipTestMP4()},
		{name: "invalid content", contentType: "text/plain", body: []byte("not an mp4")},
		{name: "invalid mp4", contentType: "video/mp4", body: []byte("not an mp4 despite the header")},
		{name: "redirect", redirect: true},
	} {
		t.Run(test.name, func(t *testing.T) {
			item := mobileClipSourceFixture()
			var redirectCalls atomic.Int64
			redirectTarget := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { redirectCalls.Add(1) }))
			defer redirectTarget.Close()
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if strings.HasPrefix(r.URL.Path, "/source/") {
					_ = json.NewEncoder(w).Encode(mobileSourceDetail{Schema: mobileSourceDetailSchema, Event: item, Context: []mobileSourceItem{}})
					return
				}
				if test.redirect {
					http.Redirect(w, r, redirectTarget.URL+"/stolen", http.StatusFound)
					return
				}
				w.Header().Set("Content-Type", test.contentType)
				_, _ = w.Write(test.body)
			}))
			defer upstream.Close()
			api := newMobileClipTestAPI(upstream.URL)
			if test.name == "oversize" {
				api.clipMaxBytes = int64(len(test.body) - 1)
			}
			recorder := serveMobileClipRequest(api, item.EventKey, nil)
			if recorder.Code != http.StatusBadGateway || redirectCalls.Load() != 0 {
				t.Fatalf("status=%d redirects=%d body=%s", recorder.Code, redirectCalls.Load(), recorder.Body.String())
			}
			assertMobileAPIError(t, recorder.Body.Bytes(), "clip_upstream_unavailable")
		})
	}
}

func TestMobileEventClipSourceRedirectDoesNotLeakPrivateToken(t *testing.T) {
	var redirectedCalls atomic.Int64
	redirectTarget := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {
		redirectedCalls.Add(1)
	}))
	defer redirectTarget.Close()
	source := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		http.Redirect(w, r, redirectTarget.URL+"/capture", http.StatusFound)
	}))
	defer source.Close()
	api := newMobileClipTestAPI(source.URL)
	item := mobileClipSourceFixture()
	recorder := serveMobileClipRequest(api, item.EventKey, nil)
	if recorder.Code != http.StatusServiceUnavailable || redirectedCalls.Load() != 0 {
		t.Fatalf("status=%d redirected_calls=%d body=%s", recorder.Code, redirectedCalls.Load(), recorder.Body.String())
	}
	assertMobileAPIError(t, recorder.Body.Bytes(), "upstream_unavailable")
}

func TestMobileEventClipCancellationStopsUpstreamWithoutPartialResponse(t *testing.T) {
	item := mobileClipSourceFixture()
	started := make(chan struct{})
	upstreamCancelled := make(chan struct{})
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasPrefix(r.URL.Path, "/source/") {
			_ = json.NewEncoder(w).Encode(mobileSourceDetail{Schema: mobileSourceDetailSchema, Event: item, Context: []mobileSourceItem{}})
			return
		}
		close(started)
		<-r.Context().Done()
		close(upstreamCancelled)
	}))
	defer upstream.Close()
	api := newMobileClipTestAPI(upstream.URL)
	ctx, cancel := context.WithCancel(context.Background())
	request := httptest.NewRequest(http.MethodGet, "/api/v1/events/"+item.EventKey+"/clip", nil).WithContext(ctx)
	request.SetPathValue("event_key", item.EventKey)
	recorder := httptest.NewRecorder()
	done := make(chan struct{})
	go func() {
		api.serveEventClip(recorder, request)
		close(done)
	}()
	select {
	case <-started:
	case <-time.After(time.Second):
		t.Fatal("clip upstream did not start")
	}
	cancel()
	for name, ch := range map[string]<-chan struct{}{"upstream cancellation": upstreamCancelled, "handler return": done} {
		select {
		case <-ch:
		case <-time.After(time.Second):
			t.Fatalf("timed out waiting for %s", name)
		}
	}
	if recorder.Body.Len() != 0 {
		t.Fatalf("cancellation wrote a partial response: %q", recorder.Body.String())
	}
}

func TestMobileEventClipProjectionAndBootstrapOnlyClaimConfiguredReadiness(t *testing.T) {
	item := mobileClipSourceFixture()
	item.Event.Metadata["clip.partial"] = "true"
	api := newMobileEventsAPI(true, "http://127.0.0.1/source", mobileEventsTestToken)
	projected, ok := api.projectSourceItem(item)
	if !ok || projected.summary["clip"].(map[string]any)["status"] != "pending" {
		t.Fatalf("disabled projection=%#v ok=%v", projected.summary, ok)
	}
	api.configureClips(true, "http://127.0.0.1:9996", "http://127.0.0.1:9093/pinned", "camera")
	projected, ok = api.projectSourceItem(item)
	clip := projected.summary["clip"].(map[string]any)
	if !ok || clip["status"] != "partial" || clip["partial"] != true || clip["playback_url"] != "/api/v1/events/"+item.EventKey+"/clip" {
		t.Fatalf("ready projection=%#v ok=%v", clip, ok)
	}
	p := &proxy{mobileEvents: api, now: time.Now}
	recorder := httptest.NewRecorder()
	p.serveMobileBootstrap(recorder, httptest.NewRequest(http.MethodGet, "/api/v1/bootstrap", nil))
	var bootstrap mobileBootstrap
	if err := json.Unmarshal(recorder.Body.Bytes(), &bootstrap); err != nil {
		t.Fatal(err)
	}
	if !bootstrap.Capabilities.EventClip.Enabled || bootstrap.Capabilities.EventClip.Status != "ready" {
		t.Fatalf("event clip capability=%#v", bootstrap.Capabilities.EventClip)
	}
}

// TestMobileEventClipCompletedAmendmentProjectsReady proves a completed event
// — the notifier's clip.completed amendment, which carries an
// explicit clip.partial="false" and the extended range — projects as ready with
// the longer duration, exactly like any other non-partial record.
func TestMobileEventClipCompletedAmendmentProjectsReady(t *testing.T) {
	item := mobileClipSourceFixture()
	item.Event.Metadata["clip.pinned"] = "true"
	item.Event.Metadata["clip.partial"] = "true"
	api := newMobileEventsAPI(true, "http://127.0.0.1/source", mobileEventsTestToken)
	api.configureClips(true, "http://127.0.0.1:9996", "http://127.0.0.1:9093/pinned", "camera")

	// While the person is on scene the pinned clip is partial (75s span).
	projected, ok := api.projectSourceItem(item)
	if !ok {
		t.Fatal("projection failed")
	}
	clip := projected.summary["clip"].(map[string]any)
	if clip["status"] != "partial" || clip["partial"] != true {
		t.Fatalf("partial projection=%#v", clip)
	}
	if clip["duration_seconds"] != 75.0 {
		t.Fatalf("partial duration=%#v, want 75", clip["duration_seconds"])
	}

	// The completion amendment: same pinned path, extended range, explicit
	// clip.partial="false", clip.completed="true".
	item.Event.Metadata["clip.partial"] = "false"
	item.Event.Metadata["clip.completed"] = "true"
	item.Event.Metadata["clip.t2"] = "2026-01-04T20:02:00Z"
	projected, ok = api.projectSourceItem(item)
	if !ok {
		t.Fatal("projection failed")
	}
	clip = projected.summary["clip"].(map[string]any)
	if clip["status"] != "ready" {
		t.Fatalf("completed projection=%#v, want ready", clip)
	}
	if clip["partial"] != false {
		t.Fatalf("completed partial flag=%#v, want false", clip["partial"])
	}
	if clip["duration_seconds"] != 150.0 {
		t.Fatalf("completed duration=%#v, want the extended 150", clip["duration_seconds"])
	}
	if clip["playback_url"] != "/api/v1/events/"+item.EventKey+"/clip" {
		t.Fatalf("completed playback_url=%#v", clip["playback_url"])
	}
}

// TestMobileEventClipLongCompletedEpisodeIsPlayable: the notifier re-pins a
// person/interaction clip as the full episode, capped at 300 s. A
// 288 s completed clip — longer than the old 180 s mobile bound — must project
// as ready and its range must be served, from the pinned file and, when that
// file is gone, from the recorder's virtual range. A range past the 300 s bound
// is still refused.
func TestMobileEventClipLongCompletedEpisodeIsPlayable(t *testing.T) {
	completed := func() mobileSourceItem {
		item := mobileClipSourceFixture()
		for k, v := range map[string]string{
			"clip.t1":          "2026-01-04T19:59:30Z",
			"clip.t2":          "2026-01-04T20:04:18Z", // 288 s
			"clip.pinned":      "true",
			"clip.partial":     "false",
			"clip.completed":   "true",
			"clip.gap":         "false",
			"clip.gap_seconds": "0",
			"clip.stitched":    "1",
		} {
			item.Event.Metadata[k] = v
		}
		return item
	}

	t.Run("projects ready", func(t *testing.T) {
		item := completed()
		api := newMobileEventsAPI(true, "http://127.0.0.1/source", mobileEventsTestToken)
		api.configureClips(true, "http://127.0.0.1:9996", "http://127.0.0.1:9093/pinned", "camera")
		projected, ok := api.projectSourceItem(item)
		if !ok {
			t.Fatal("projection failed")
		}
		clip := projected.summary["clip"].(map[string]any)
		if clip["status"] != "ready" || clip["partial"] != false {
			t.Fatalf("288s completed projection=%#v, want ready", clip)
		}
		if clip["duration_seconds"] != 288.0 {
			t.Fatalf("duration=%#v, want 288", clip["duration_seconds"])
		}
		if clip["playback_url"] != "/api/v1/events/"+item.EventKey+"/clip" {
			t.Fatalf("playback_url=%#v", clip["playback_url"])
		}
	})

	for _, test := range []struct {
		name         string
		pinnedExists bool
	}{
		{name: "serves pinned file", pinnedExists: true},
		{name: "serves virtual range when pinned file is gone", pinnedExists: false},
	} {
		t.Run(test.name, func(t *testing.T) {
			item := completed()
			mp4 := mobileClipTestMP4()
			var pinnedCalls, playbackCalls atomic.Int64
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				switch {
				case strings.HasPrefix(r.URL.Path, "/source/"):
					_ = json.NewEncoder(w).Encode(mobileSourceDetail{Schema: mobileSourceDetailSchema, Event: item, Context: []mobileSourceItem{}})
				case r.URL.Path == "/pinned/event-1":
					pinnedCalls.Add(1)
					if !test.pinnedExists {
						http.NotFound(w, r)
						return
					}
					w.Header().Set("Content-Type", "video/mp4")
					_, _ = w.Write(mp4)
				case r.URL.Path == "/get":
					playbackCalls.Add(1)
					if got := r.URL.Query().Get("start"); got != "2026-01-04T19:59:30Z" {
						t.Errorf("start=%q", got)
					}
					if got := r.URL.Query().Get("duration"); got != "288" {
						t.Errorf("duration=%q, want 288", got)
					}
					w.Header().Set("Content-Type", "video/mp4")
					_, _ = w.Write(mp4)
				default:
					t.Errorf("unexpected upstream request %s", r.URL.Path)
				}
			}))
			defer upstream.Close()
			api := newMobileClipTestAPI(upstream.URL)

			recorder := serveMobileClipRequest(api, item.EventKey, nil)
			if recorder.Code != http.StatusOK || string(recorder.Body.Bytes()) != string(mp4) {
				t.Fatalf("status=%d body=%s", recorder.Code, recorder.Body.String())
			}
			wantPlayback := int64(0)
			if !test.pinnedExists {
				wantPlayback = 1
			}
			if pinnedCalls.Load() != 1 || playbackCalls.Load() != wantPlayback {
				t.Fatalf("pinned_calls=%d playback_calls=%d, want 1 and %d", pinnedCalls.Load(), playbackCalls.Load(), wantPlayback)
			}
		})
	}

	t.Run("range past the bound is refused", func(t *testing.T) {
		metadata := completed().Event.Metadata
		metadata["clip.t2"] = "2026-01-04T20:04:31Z" // 301 s
		if got := mobileEventClip(metadata)["status"]; got != "missing" {
			t.Fatalf("301s status=%#v, want missing", got)
		}
		if _, _, state := resolveMobileClipRange(metadata, time.Date(2026, 1, 4, 21, 0, 0, 0, time.UTC)); state != "missing" {
			t.Fatalf("301s range state=%q, want missing", state)
		}
	})
}

func TestMobileEventClipRouteUsesExistingOwnerMiddleware(t *testing.T) {
	item := mobileClipSourceFixture()
	mp4 := mobileClipTestMP4()
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasPrefix(r.URL.Path, "/source/") {
			_ = json.NewEncoder(w).Encode(mobileSourceDetail{Schema: mobileSourceDetailSchema, Event: item, Context: []mobileSourceItem{}})
			return
		}
		w.Header().Set("Content-Type", "video/mp4")
		_, _ = w.Write(mp4)
	}))
	defer upstream.Close()
	cfg := newTestConfig(t, "", "")
	cfg.mobileEventsEnabled = true
	cfg.mobileEventsSourceURL = upstream.URL + "/source"
	cfg.mobileEventsSourceToken = mobileEventsTestToken
	cfg.mobileEventClipsEnabled = true
	cfg.mobileEventClipPath = "camera"
	cfg.clipPlaybackBase = upstream.URL
	cfg.notifierPinnedBase = upstream.URL + "/pinned/"
	const token = testToken
	mw := tokenMiddleware()
	server := httptest.NewServer(buildMux(cfg, mw))
	defer server.Close()
	if code := getCode(t, server.URL+"/api/v1/events/"+item.EventKey+"/clip", ""); code != http.StatusUnauthorized {
		t.Fatalf("unauthenticated status=%d", code)
	}
	if code := getCode(t, server.URL+"/api/v1/events/"+item.EventKey+"/clip", token); code != http.StatusOK {
		t.Fatalf("authenticated status=%d", code)
	}
}

func mobileClipSourceFixture() mobileSourceItem {
	item := mobileEventsSourceFixture("event-1", "2026-01-04T20:00:00Z")
	item.Event.Metadata = map[string]string{
		"clip.t1": "2026-01-04T19:59:30Z",
		"clip.t2": "2026-01-04T20:00:45Z",
	}
	return item
}

func newMobileClipTestAPI(base string) *mobileEventsAPI {
	api := newMobileEventsAPI(true, base+"/source", mobileEventsTestToken)
	api.configureClips(true, base, base+"/pinned", "camera")
	api.now = func() time.Time { return time.Date(2026, 1, 4, 21, 0, 0, 0, time.UTC) }
	return api
}

func serveMobileClipRequest(api *mobileEventsAPI, eventKey string, ctx context.Context) *httptest.ResponseRecorder {
	request := httptest.NewRequest(http.MethodGet, "/api/v1/events/"+eventKey+"/clip", nil)
	if ctx != nil {
		request = request.WithContext(ctx)
	}
	request.SetPathValue("event_key", eventKey)
	recorder := httptest.NewRecorder()
	api.serveEventClip(recorder, request)
	return recorder
}

func assertMobileClipSourceRequest(t *testing.T, r *http.Request, eventKey string) {
	t.Helper()
	if r.URL.Path != "/source/"+eventKey || r.URL.Query().Get("context_before_s") != "0" || r.URL.Query().Get("context_after_s") != "0" {
		t.Fatalf("source target=%s?%s", r.URL.Path, r.URL.RawQuery)
	}
	if r.Header.Get("Authorization") != "Bearer "+mobileEventsTestToken {
		t.Fatalf("source Authorization=%q", r.Header.Get("Authorization"))
	}
}

func mobileClipTestMP4() []byte {
	return []byte{0, 0, 0, 20, 'f', 't', 'y', 'p', 'm', 'p', '4', '2', 0, 0, 0, 0, 'm', 'p', '4', '2'}
}

// TestMobileEventClipBoundsConcurrentDownloads: each clip is buffered in
// memory, so only mobileEventClipConcurrency downloads run at once and the
// next one is refused with a retryable 503 instead of growing memory.
func TestMobileEventClipBoundsConcurrentDownloads(t *testing.T) {
	item := mobileClipSourceFixture()
	release := make(chan struct{})
	var started atomic.Int64
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasPrefix(r.URL.Path, "/source/") {
			_ = json.NewEncoder(w).Encode(mobileSourceDetail{Schema: mobileSourceDetailSchema, Event: item, Context: []mobileSourceItem{}})
			return
		}
		started.Add(1)
		<-release
		w.Header().Set("Content-Type", "video/mp4")
		_, _ = w.Write(mobileClipTestMP4())
	}))
	defer upstream.Close()
	defer close(release)
	api := newMobileClipTestAPI(upstream.URL)

	done := make(chan *httptest.ResponseRecorder, mobileEventClipConcurrency)
	for i := 0; i < mobileEventClipConcurrency; i++ {
		go func() { done <- serveMobileClipRequest(api, item.EventKey, nil) }()
	}
	deadline := time.Now().Add(2 * time.Second)
	for started.Load() < mobileEventClipConcurrency {
		if time.Now().After(deadline) {
			t.Fatalf("only %d downloads started", started.Load())
		}
		time.Sleep(5 * time.Millisecond)
	}
	extra := serveMobileClipRequest(api, item.EventKey, nil)
	if extra.Code != http.StatusServiceUnavailable || !strings.Contains(extra.Body.String(), "clip_busy") {
		t.Fatalf("download beyond the limit = %d %s, want 503 clip_busy", extra.Code, extra.Body.String())
	}
	if started.Load() != mobileEventClipConcurrency {
		t.Fatalf("a refused download reached the recorder: %d started", started.Load())
	}
}
