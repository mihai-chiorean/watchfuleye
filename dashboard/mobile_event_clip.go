package main

import (
	"context"
	"errors"
	"io"
	"mime"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

const (
	mobileEventClipMaxBytes = int64(64 << 20)
	mobileEventClipTimeout  = 30 * time.Second
	mobileEventClipGrace    = 3 * time.Second
	// mobileEventClipConcurrency × mobileEventClipMaxBytes is the most clip
	// data held in memory at once (128 MiB; the compose service has 256 MiB).
	mobileEventClipConcurrency = 2
)

func (a *mobileEventsAPI) configureClips(enabled bool, playbackBase, pinnedBase, path string) {
	a.clipsEnabled = enabled
	a.clipPlaybackBase = parseMobileClipBase(playbackBase)
	a.clipPinnedBase = parseMobileClipBase(pinnedBase)
	a.clipPath = path
	a.clipClient = &http.Client{
		Timeout: mobileEventClipTimeout,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
	a.clipMaxBytes = mobileEventClipMaxBytes
	a.clipSlots = make(chan struct{}, mobileEventClipConcurrency)
	a.clipTimeout = mobileEventClipTimeout
}

func parseMobileClipBase(raw string) *url.URL {
	parsed, err := url.Parse(strings.TrimRight(raw, "/"))
	if err != nil || (parsed.Scheme != "http" && parsed.Scheme != "https") || parsed.Host == "" || parsed.User != nil || parsed.RawQuery != "" || parsed.Fragment != "" {
		return nil
	}
	return parsed
}

func (a *mobileEventsAPI) clipsReady() bool {
	return a != nil && a.clipsEnabled && a.ready() && a.clipPlaybackBase != nil &&
		a.clipPinnedBase != nil && clipPathRE.MatchString(a.clipPath) &&
		a.clipClient != nil && a.clipMaxBytes > 0 && a.clipTimeout > 0
}

func (a *mobileEventsAPI) mobileEventClipProjection(eventKey string, metadata map[string]string) map[string]any {
	projection := mobileEventClip(metadata)
	if projection["status"] != "pending" || !a.clipsReady() {
		return projection
	}
	_, _, rangeState := resolveMobileClipRange(metadata, a.now())
	if rangeState != "ready" {
		return projection
	}
	partial := metadata["clip.partial"] == "true"
	status := "ready"
	if partial {
		status = "partial"
	}
	projection["status"] = status
	projection["partial"] = partial
	projection["playback_url"] = "/api/v1/events/" + url.PathEscape(eventKey) + "/clip"
	return projection
}

func (a *mobileEventsAPI) serveEventClip(w http.ResponseWriter, r *http.Request) {
	if !a.clipsReady() {
		writeMobileError(w, http.StatusServiceUnavailable, "clip_upstream_unavailable", true, "event clip playback is not enabled")
		return
	}
	if r.URL.RawQuery != "" {
		writeMobileError(w, http.StatusBadRequest, "validation_failed", false, "event clip requests do not accept query parameters")
		return
	}
	eventKey := r.PathValue("event_key")
	if !validMobileEventKey(eventKey) {
		writeMobileError(w, http.StatusBadRequest, "validation_failed", false, "event key is malformed")
		return
	}

	detailURL := *a.sourceURL
	detailURL.Path = strings.TrimRight(detailURL.Path, "/") + "/" + eventKey
	query := url.Values{"context_before_s": {"0"}, "context_after_s": {"0"}}
	var source mobileSourceDetail
	status, err := a.getSourceJSON(r, &detailURL, query, mobileSourceDetailMaxBytes, &source)
	if err != nil {
		a.writeSourceError(w, status, err, true)
		return
	}
	if source.Schema != mobileSourceDetailSchema || source.Event.EventKey != eventKey {
		writeMobileError(w, http.StatusServiceUnavailable, "upstream_unavailable", true, "event source returned invalid detail")
		return
	}
	if _, ok := projectMobileSourceItem(source.Event); !ok {
		writeMobileError(w, http.StatusServiceUnavailable, "upstream_unavailable", true, "event source returned an invalid item")
		return
	}

	start, end, state := resolveMobileClipRange(source.Event.Event.Metadata, a.now())
	switch state {
	case "pending":
		writeMobileError(w, http.StatusConflict, "clip_pending", true, "event clip is still being recorded")
		return
	case "gap", "missing":
		writeMobileError(w, http.StatusNotFound, "clip_unavailable", false, "event clip is not available")
		return
	}

	if a.clipSlots != nil {
		select {
		case a.clipSlots <- struct{}{}:
			defer func() { <-a.clipSlots }()
		default:
			w.Header().Set("Retry-After", "2")
			writeMobileError(w, http.StatusServiceUnavailable, "clip_busy", true, "too many clip downloads in progress")
			return
		}
	}

	ctx, cancel := context.WithTimeout(r.Context(), a.clipTimeout)
	defer cancel()
	var body []byte
	if source.Event.Event.Metadata["clip.pinned"] == "true" {
		pinnedTarget := strings.TrimRight(a.clipPinnedBase.String(), "/") + "/" + url.PathEscape(source.Event.SourceEventID)
		body, status, err = a.fetchMobileClip(ctx, pinnedTarget)
		if err == nil {
			a.writeMobileClip(w, body)
			return
		}
		if ctx.Err() != nil {
			a.writeMobileClipContextError(w, r, ctx.Err())
			return
		}
		// A retained file can disappear independently of the authoritative range.
		// Only a definite not-found falls back to the recorder; malformed,
		// oversized, redirected, or failed pinned responses stay visible failures.
		if status != http.StatusNotFound {
			a.writeMobileClipUpstreamError(w, status)
			return
		}
	}

	virtualTarget := *a.clipPlaybackBase
	virtualTarget.Path = strings.TrimRight(virtualTarget.Path, "/") + "/get"
	query = url.Values{
		"path":     {a.clipPath},
		"start":    {start.UTC().Format(time.RFC3339)},
		"duration": {strconv.FormatFloat(end.Sub(start).Seconds(), 'f', -1, 64)},
	}
	virtualTarget.RawQuery = query.Encode()
	body, status, err = a.fetchMobileClip(ctx, virtualTarget.String())
	if err != nil {
		if ctx.Err() != nil {
			a.writeMobileClipContextError(w, r, ctx.Err())
			return
		}
		if status == http.StatusNotFound {
			writeMobileError(w, http.StatusNotFound, "clip_unavailable", false, "event clip is not available")
			return
		}
		a.writeMobileClipUpstreamError(w, status)
		return
	}
	a.writeMobileClip(w, body)
}

func resolveMobileClipRange(metadata map[string]string, now time.Time) (time.Time, time.Time, string) {
	if metadata["clip.gap"] == "true" {
		return time.Time{}, time.Time{}, "gap"
	}
	start, startErr := time.Parse(time.RFC3339, metadata["clip.t1"])
	end, endErr := time.Parse(time.RFC3339, metadata["clip.t2"])
	if startErr != nil || endErr != nil || !end.After(start) || end.Sub(start) > mobileEventClipMaxSeconds*time.Second {
		return time.Time{}, time.Time{}, "missing"
	}
	if metadata["clip.pinned"] != "true" && end.Add(mobileEventClipGrace).After(now) {
		return start, end, "pending"
	}
	return start, end, "ready"
}

func (a *mobileEventsAPI) fetchMobileClip(ctx context.Context, target string) ([]byte, int, error) {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, target, nil)
	if err != nil {
		return nil, 0, err
	}
	response, err := a.clipClient.Do(request)
	if err != nil {
		return nil, 0, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		_, _ = io.Copy(io.Discard, io.LimitReader(response.Body, 64<<10))
		return nil, response.StatusCode, errors.New("unexpected clip upstream status")
	}
	if response.ContentLength == 0 || response.ContentLength > a.clipMaxBytes {
		return nil, response.StatusCode, errors.New("clip content length is empty or exceeds limit")
	}
	mediaType, _, err := mime.ParseMediaType(response.Header.Get("Content-Type"))
	if err != nil || mediaType != "video/mp4" {
		return nil, response.StatusCode, errors.New("clip content type is not video/mp4")
	}
	body, err := io.ReadAll(io.LimitReader(response.Body, a.clipMaxBytes+1))
	if err != nil {
		return nil, response.StatusCode, err
	}
	if int64(len(body)) > a.clipMaxBytes {
		return nil, response.StatusCode, errors.New("clip response exceeds byte limit")
	}
	if !validMobileMP4(body) {
		return nil, response.StatusCode, errors.New("clip response is not a supported MP4")
	}
	return body, response.StatusCode, nil
}

func validMobileMP4(body []byte) bool {
	// Use net/http's maintained content sniffer instead of growing another
	// ISO-BMFF parser in the gateway. Together with the upstream media-type and
	// non-empty/size checks this rejects HTML/JSON errors and malformed headers.
	return len(body) >= 12 && http.DetectContentType(body) == "video/mp4"
}

func (a *mobileEventsAPI) writeMobileClip(w http.ResponseWriter, body []byte) {
	w.Header().Set("Content-Type", "video/mp4")
	w.Header().Set("Content-Length", strconv.Itoa(len(body)))
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Pragma", "no-cache")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(body)
}

func (a *mobileEventsAPI) writeMobileClipContextError(w http.ResponseWriter, r *http.Request, _ error) {
	if r.Context().Err() != nil {
		return
	}
	writeMobileError(w, http.StatusServiceUnavailable, "clip_upstream_unavailable", true, "event clip request timed out")
}

func (a *mobileEventsAPI) writeMobileClipUpstreamError(w http.ResponseWriter, status int) {
	responseStatus := http.StatusBadGateway
	if status == 0 || status >= 500 {
		responseStatus = http.StatusServiceUnavailable
	}
	writeMobileError(w, responseStatus, "clip_upstream_unavailable", true, "event clip is temporarily unavailable")
}
