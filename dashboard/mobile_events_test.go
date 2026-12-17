package main

import (
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strconv"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

const mobileEventsTestToken = "mobile-events-test-token-32-bytes-long"

func TestMobileEventsDisabledFailsHonestlyWithoutCallingSource(t *testing.T) {
	var calls atomic.Int64
	upstream := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { calls.Add(1) }))
	defer upstream.Close()
	api := newMobileEventsAPI(false, upstream.URL, mobileEventsTestToken)
	recorder := httptest.NewRecorder()
	api.serveEvents(recorder, httptest.NewRequest(http.MethodGet, "/api/v1/events", nil))
	if recorder.Code != http.StatusServiceUnavailable || calls.Load() != 0 {
		t.Fatalf("status=%d calls=%d body=%s", recorder.Code, calls.Load(), recorder.Body.String())
	}
	assertMobileAPIError(t, recorder.Body.Bytes(), "events_unavailable")
}

func TestMobileEventsConfigurationFailsClosed(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	cfg.mobileEventsEnabled = true
	cfg.mobileEventsSourceURL = "http://192.0.2.28:9093/api/events/mobile-source/v1"
	if err := cfg.Validate(); err == nil || !strings.Contains(err.Error(), "HISTORY_V2_TOKEN") {
		t.Fatalf("missing token error=%v", err)
	}
	cfg.mobileEventsSourceToken = mobileEventsTestToken
	if err := cfg.Validate(); err != nil {
		t.Fatalf("valid mobile source config: %v", err)
	}
	cfg.mobileEventsSourceURL = "file:///tmp/events"
	if err := cfg.Validate(); err == nil || !strings.Contains(err.Error(), "NOTIFIER_URL") {
		t.Fatalf("invalid source URL error=%v", err)
	}
}

func TestMobileEventClipConfigurationFailsClosed(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	cfg.mobileEventClipsEnabled = true
	if err := cfg.Validate(); err == nil || !strings.Contains(err.Error(), "MOBILE_EVENTS_ENABLED") {
		t.Fatalf("clips without events error=%v", err)
	}
	cfg.mobileEventsEnabled = true
	cfg.mobileEventsSourceURL = "http://192.0.2.28:9093/api/events/mobile-source/v1"
	cfg.mobileEventsSourceToken = mobileEventsTestToken
	cfg.clipPlaybackBase = "http://192.0.2.28:9996"
	cfg.notifierPinnedBase = "http://192.0.2.28:9093/api/events/pinned/"
	cfg.mobileEventClipPath = "../camera"
	if err := cfg.Validate(); err == nil || !strings.Contains(err.Error(), "MOBILE_EVENT_CLIP_PATH") {
		t.Fatalf("invalid clip path error=%v", err)
	}
	cfg.mobileEventClipPath = "camera"
	cfg.clipPlaybackBase = "http://192.0.2.28:9996/get?path=client-controlled"
	if err := cfg.Validate(); err == nil || !strings.Contains(err.Error(), "RECORDER_URL") {
		t.Fatalf("invalid playback base error=%v", err)
	}
	cfg.clipPlaybackBase = "http://192.0.2.28:9996"
	if err := cfg.Validate(); err != nil {
		t.Fatalf("valid mobile clip config: %v", err)
	}
}

func TestMobileEventsProjectsAuthoritativePageAndSupportsConditionalNewestRead(t *testing.T) {
	item := mobileEventsSourceFixture("bike-1", "2026-01-04T20:00:00Z")
	item.Event.Kind = "gone"
	item.Event.Metadata = map[string]string{
		"alert": "bike_gone", "description": "The owner rode the motorcycle out of the zone.",
		"vlm_tamper_evidence": "none", "vlm_tamper_likelihood": "0.08", "vlm_alert_validity": "invalidated",
		"clip.t1": "2026-01-04T19:59:30Z", "clip.t2": "2026-01-04T20:00:45Z",
	}
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer "+mobileEventsTestToken {
			t.Fatalf("Authorization=%q", r.Header.Get("Authorization"))
		}
		if r.URL.Query().Get("limit") != "100" || r.URL.Query().Get("alert_only") != "true" {
			t.Fatalf("query=%s", r.URL.RawQuery)
		}
		_ = json.NewEncoder(w).Encode(mobileSourcePage{
			Schema: mobileSourcePageSchema, RetentionGeneration: 4, Items: []mobileSourceItem{item},
		})
	}))
	defer upstream.Close()
	api := newMobileEventsAPI(true, upstream.URL, mobileEventsTestToken)
	request := httptest.NewRequest(http.MethodGet, "/api/v1/events?limit=100&alert_only=true", nil)
	first := httptest.NewRecorder()
	api.serveEvents(first, request)
	if first.Code != http.StatusOK || first.Header().Get("ETag") == "" {
		t.Fatalf("status=%d headers=%v body=%s", first.Code, first.Header(), first.Body.String())
	}
	var page struct {
		Schema      string           `json:"schema"`
		NextCursor  *string          `json:"next_cursor"`
		EmptyReason *string          `json:"empty_reason"`
		Items       []map[string]any `json:"items"`
	}
	if err := json.Unmarshal(first.Body.Bytes(), &page); err != nil {
		t.Fatal(err)
	}
	if page.Schema != "swift-edge-vision.event-page/v1" || page.EmptyReason != nil || len(page.Items) != 1 {
		t.Fatalf("page=%#v", page)
	}
	summary := page.Items[0]
	if summary["etag"] != item.SourceETag || summary["revision"] != float64(item.SourceRevision) || summary["occurrence_quality"] != "exact" {
		t.Fatalf("identity=%#v", summary)
	}
	description := summary["description"].(map[string]any)
	if description["status"] != "ready" || description["verifier"] != "invalidated" || description["assessment"] == nil {
		t.Fatalf("description=%#v", description)
	}
	clip := summary["clip"].(map[string]any)
	if clip["status"] != "pending" || clip["duration_seconds"] != 75.0 || clip["playback_url"] != nil {
		t.Fatalf("clip=%#v", clip)
	}

	conditional := httptest.NewRequest(http.MethodGet, "/api/v1/events?limit=100&alert_only=true", nil)
	conditional.Header.Set("If-None-Match", first.Header().Get("ETag"))
	notModified := httptest.NewRecorder()
	api.serveEvents(notModified, conditional)
	if notModified.Code != http.StatusNotModified || notModified.Body.Len() != 0 {
		t.Fatalf("conditional status=%d body=%s", notModified.Code, notModified.Body.String())
	}
}

func TestMobileFeedbackSummaryMarksAnAmendedEventAsConflict(t *testing.T) {
	feedback := &mobileFeedbackResource{
		FeedbackID: "feedback-1",
		Target:     mobileFeedbackTarget{EventID: "bike-1", EventETag: "event-v1"},
	}
	projection := mobileFeedbackSummary(feedback, "event-v2")
	if projection["status"] != "conflict" || projection["latest_feedback_id"] != "feedback-1" {
		t.Fatalf("feedback projection=%#v", projection)
	}
}

func TestMobileEventsEmptyPageIsNotAnUpstreamFailure(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(w).Encode(mobileSourcePage{Schema: mobileSourcePageSchema, RetentionGeneration: 1, Items: []mobileSourceItem{}})
	}))
	defer upstream.Close()
	api := newMobileEventsAPI(true, upstream.URL, mobileEventsTestToken)
	recorder := httptest.NewRecorder()
	api.serveEvents(recorder, httptest.NewRequest(http.MethodGet, "/api/v1/events", nil))
	var page map[string]any
	if err := json.Unmarshal(recorder.Body.Bytes(), &page); err != nil {
		t.Fatal(err)
	}
	if recorder.Code != http.StatusOK || page["empty_reason"] != "no_events" {
		t.Fatalf("status=%d page=%#v", recorder.Code, page)
	}
}

func TestMobileDescriptionProjectsDurableJobStates(t *testing.T) {
	cases := []struct {
		name     string
		metadata map[string]string
		want     string
		wantText any
	}{
		{name: "implicit pending", metadata: map[string]string{"alert": "person_at_bike"}, want: "pending"},
		{name: "retryable", metadata: map[string]string{"alert": "interaction_observed", "description.status": "retryable"}, want: "retryable"},
		{name: "failed", metadata: map[string]string{"alert": "interaction_observed", "description.status": "failed"}, want: "failed"},
		{name: "ready", metadata: map[string]string{"alert": "person_at_bike", "description": "A person walked past."}, want: "ready", wantText: "A person walked past."},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := mobileDescription(mobileSourceEvent{Kind: "present", Metadata: tc.metadata})
			if got["status"] != tc.want || got["text"] != tc.wantText {
				t.Fatalf("mobileDescription=%#v, want status=%q text=%#v", got, tc.want, tc.wantText)
			}
		})
	}
}

func TestMobileEventsAttachCurrentFeedbackWithoutOwningEventState(t *testing.T) {
	feedback := newMobileFeedbackAPI(true, filepath.Join(t.TempDir(), "feedback.db"), time.Now)
	t.Cleanup(feedback.close)
	put := putMobileFeedback(t, feedback, "op-1", validMobileFeedbackBody("feedback-1", "op-1", "bike-1"))
	if put.Code != http.StatusOK {
		t.Fatalf("feedback status=%d body=%s", put.Code, put.Body.String())
	}
	item := mobileEventsSourceFixture("bike-1", "2026-01-04T20:00:00Z")
	item.SourceETag = "event-v1"
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasSuffix(r.URL.Path, "/"+item.EventKey) {
			_ = json.NewEncoder(w).Encode(mobileSourceDetail{
				Schema: mobileSourceDetailSchema, Event: item, Context: []mobileSourceItem{},
			})
			return
		}
		_ = json.NewEncoder(w).Encode(mobileSourcePage{
			Schema: mobileSourcePageSchema, RetentionGeneration: 1, Items: []mobileSourceItem{item},
		})
	}))
	defer upstream.Close()
	api := newMobileEventsAPI(true, upstream.URL, mobileEventsTestToken)
	api.feedback = feedback

	pageRecorder := httptest.NewRecorder()
	api.serveEvents(pageRecorder, httptest.NewRequest(http.MethodGet, "/api/v1/events", nil))
	var page struct {
		Items []map[string]any `json:"items"`
	}
	if err := json.Unmarshal(pageRecorder.Body.Bytes(), &page); err != nil {
		t.Fatal(err)
	}
	pageFeedback := page.Items[0]["feedback"].(map[string]any)
	if pageFeedback["status"] != "reviewed" || pageFeedback["latest_feedback_id"] != "feedback-1" {
		t.Fatalf("summary feedback=%#v", pageFeedback)
	}

	detailRequest := httptest.NewRequest(http.MethodGet, "/api/v1/events/"+item.EventKey, nil)
	detailRequest.SetPathValue("event_key", item.EventKey)
	detailRecorder := httptest.NewRecorder()
	api.serveEventDetail(detailRecorder, detailRequest)
	var detail map[string]any
	if err := json.Unmarshal(detailRecorder.Body.Bytes(), &detail); err != nil {
		t.Fatal(err)
	}
	detailFeedback := detail["feedback"].(map[string]any)
	if detailFeedback["feedback_id"] != "feedback-1" {
		t.Fatalf("detail feedback=%#v", detailFeedback)
	}
}

func TestMobileEventDetailProjectsFSMInteractionAndTimeline(t *testing.T) {
	selected := mobileEventsSourceFixture("interaction-1", "2026-01-04T20:00:00Z")
	selected.Event.Metadata = map[string]string{
		"alert": "interaction_observed", "interaction.schema": "swift-edge-vision.interaction-evidence/v1",
		"interaction.evidence": `{"schema":"swift-edge-vision.interaction-evidence/v1","candidate":"person_bike"}`,
	}
	context := mobileEventsSourceFixture("person-before", "2026-01-04T19:59:30Z")
	fsm := json.RawMessage(`{"quality":"reconstructed","captured_at":null,"reconstruction_window":{"from":"2026-01-04T19:58:00Z","to":"2026-01-04T20:02:00Z"},"reason":"durable transitions","bike":{"state":"present","ema":0.8,"raw":1,"sequence":7,"smoother":{"kind":"time_aware_ema","alpha":0.05,"tau_seconds":0.975}},"person":null,"shadow":null,"zone_spec_sha256":null}`)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !strings.HasSuffix(r.URL.Path, "/"+selected.EventKey) || r.URL.Query().Get("context_before_s") != "120" || r.URL.Query().Get("context_after_s") != "120" {
			t.Fatalf("path/query=%s?%s", r.URL.Path, r.URL.RawQuery)
		}
		_ = json.NewEncoder(w).Encode(mobileSourceDetail{
			Schema: mobileSourceDetailSchema, Event: selected, Context: []mobileSourceItem{context}, FSMEvidence: fsm,
		})
	}))
	defer upstream.Close()
	api := newMobileEventsAPI(true, upstream.URL, mobileEventsTestToken)
	request := httptest.NewRequest(http.MethodGet, "/api/v1/events/"+selected.EventKey+"?context_before_s=120&context_after_s=120", nil)
	request.SetPathValue("event_key", selected.EventKey)
	recorder := httptest.NewRecorder()
	api.serveEventDetail(recorder, request)
	if recorder.Code != http.StatusOK {
		t.Fatalf("status=%d body=%s", recorder.Code, recorder.Body.String())
	}
	var detail map[string]any
	if err := json.Unmarshal(recorder.Body.Bytes(), &detail); err != nil {
		t.Fatal(err)
	}
	if detail["schema"] != "swift-edge-vision.event-detail/v1" || detail["feedback"] != nil || detail["raw_metadata_url"] != "" {
		t.Fatalf("detail=%#v", detail)
	}
	if detail["fsm_evidence"].(map[string]any)["quality"] != "reconstructed" || detail["interaction_evidence"] == nil {
		t.Fatalf("evidence=%#v", detail)
	}
	timeline := detail["timeline"].([]any)
	if len(timeline) != 1 || timeline[0].(map[string]any)["event_id"] != "person-before" {
		t.Fatalf("timeline=%#v", timeline)
	}
}

func TestMobileEventsMapSourceErrorsAndRejectUnboundedInput(t *testing.T) {
	for _, test := range []struct {
		name       string
		upstream   int
		wantStatus int
		wantCode   string
	}{
		{name: "cursor expired", upstream: http.StatusGone, wantStatus: http.StatusGone, wantCode: "cursor_expired"},
		{name: "source unavailable", upstream: http.StatusServiceUnavailable, wantStatus: http.StatusServiceUnavailable, wantCode: "upstream_unavailable"},
	} {
		t.Run(test.name, func(t *testing.T) {
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(test.upstream) }))
			defer upstream.Close()
			api := newMobileEventsAPI(true, upstream.URL, mobileEventsTestToken)
			recorder := httptest.NewRecorder()
			api.serveEvents(recorder, httptest.NewRequest(http.MethodGet, "/api/v1/events", nil))
			if recorder.Code != test.wantStatus {
				t.Fatalf("status=%d body=%s", recorder.Code, recorder.Body.String())
			}
			assertMobileAPIError(t, recorder.Body.Bytes(), test.wantCode)
		})
	}

	api := newMobileEventsAPI(true, "http://127.0.0.1:1", mobileEventsTestToken)
	for _, target := range []string{
		"/api/v1/events?limit=101", "/api/v1/events?unknown=1", "/api/v1/events?cursor=" + strings.Repeat("x", 2049),
	} {
		recorder := httptest.NewRecorder()
		api.serveEvents(recorder, httptest.NewRequest(http.MethodGet, target, nil))
		if recorder.Code != http.StatusBadRequest {
			t.Fatalf("target=%s status=%d body=%s", target, recorder.Code, recorder.Body.String())
		}
	}
}

func TestMobileEventsRejectsInconsistentSourceIdentity(t *testing.T) {
	item := mobileEventsSourceFixture("event-1", "2026-01-04T18:00:00Z")
	item.Event.EventID = "event-2"
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		writeMobileJSON(w, http.StatusOK, mobileSourcePage{
			Schema: mobileSourcePageSchema, RetentionGeneration: 1, Items: []mobileSourceItem{item},
		})
	}))
	defer upstream.Close()

	api := newMobileEventsAPI(true, upstream.URL, mobileEventsTestToken)
	recorder := httptest.NewRecorder()
	api.serveEvents(recorder, httptest.NewRequest(http.MethodGet, "/api/v1/events", nil))
	if recorder.Code != http.StatusServiceUnavailable {
		t.Fatalf("status=%d body=%s", recorder.Code, recorder.Body.String())
	}
}

func TestMobileEventsRejectsSourceThatExceedsRequestedPage(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(w).Encode(mobileSourcePage{
			Schema: mobileSourcePageSchema, RetentionGeneration: 1,
			Items: []mobileSourceItem{
				mobileEventsSourceFixture("event-1", "2026-01-04T18:00:00Z"),
				mobileEventsSourceFixture("event-2", "2026-01-04T18:00:01Z"),
			},
		})
	}))
	defer upstream.Close()

	api := newMobileEventsAPI(true, upstream.URL, mobileEventsTestToken)
	recorder := httptest.NewRecorder()
	api.serveEvents(recorder, httptest.NewRequest(http.MethodGet, "/api/v1/events?limit=1", nil))
	if recorder.Code != http.StatusServiceUnavailable {
		t.Fatalf("status=%d body=%s", recorder.Code, recorder.Body.String())
	}
}

func TestMobileEventsRejectsOversizedSourceBody(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_, _ = w.Write([]byte(strings.Repeat("x", mobileSourcePageMaxBytes+1)))
	}))
	defer upstream.Close()

	api := newMobileEventsAPI(true, upstream.URL, mobileEventsTestToken)
	recorder := httptest.NewRecorder()
	api.serveEvents(recorder, httptest.NewRequest(http.MethodGet, "/api/v1/events", nil))
	if recorder.Code != http.StatusServiceUnavailable {
		t.Fatalf("status=%d body=%s", recorder.Code, recorder.Body.String())
	}
}

func TestMobileEventDetailRejectsExcessiveContext(t *testing.T) {
	selected := mobileEventsSourceFixture("selected", "2026-01-04T20:00:00Z")
	context := make([]mobileSourceItem, 201)
	for i := range context {
		context[i] = mobileEventsSourceFixture("context-"+strconv.Itoa(i), "2026-01-04T19:59:00Z")
	}
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		_ = json.NewEncoder(w).Encode(mobileSourceDetail{
			Schema: mobileSourceDetailSchema, Event: selected, Context: context,
		})
	}))
	defer upstream.Close()

	api := newMobileEventsAPI(true, upstream.URL, mobileEventsTestToken)
	request := httptest.NewRequest(http.MethodGet, "/api/v1/events/"+selected.EventKey, nil)
	request.SetPathValue("event_key", selected.EventKey)
	recorder := httptest.NewRecorder()
	api.serveEventDetail(recorder, request)
	if recorder.Code != http.StatusServiceUnavailable {
		t.Fatalf("status=%d body=%s", recorder.Code, recorder.Body.String())
	}
}

func TestMobileOptionalEvidenceFailsOpen(t *testing.T) {
	event := mobileEventsSourceFixture("camera-alert", "2026-01-04T20:00:00Z").Event
	event.Metadata = map[string]string{
		"alert":                 "camera_scene_moved",
		"vlm_tamper_evidence":   "direct",
		"vlm_tamper_likelihood": "NaN",
		"interaction.schema":    "swift-edge-vision.interaction-evidence/v1",
		"interaction.evidence":  "{not-json",
	}
	description := mobileDescription(event)
	if description["status"] != "unavailable" || description["assessment"] != nil {
		t.Fatalf("description=%#v", description)
	}
	if evidence := interactionEvidence(event.Metadata); evidence != nil {
		t.Fatalf("interaction evidence=%#v, want nil", evidence)
	}
	if _, err := json.Marshal(description); err != nil {
		t.Fatalf("optional evidence broke JSON encoding: %v", err)
	}
}

func TestMobileEventsTimestampsUseMillisecondPrecision(t *testing.T) {
	item := mobileEventsSourceFixture("timestamp", "2026-01-04T20:00:00.123456789Z")
	projected, ok := projectMobileSourceItem(item)
	if !ok {
		t.Fatal("item should project")
	}
	if got := projected.summary["occurred_at"]; got != "2026-01-04T20:00:00.123Z" {
		t.Fatalf("occurred_at=%v", got)
	}
}

func mobileEventsSourceFixture(id, occurredAt string) mobileSourceItem {
	eventKey := base64.RawURLEncoding.EncodeToString([]byte(id))
	return mobileSourceItem{
		Schema: "swift-edge-vision.history-v2-item/v1", EventKey: eventKey,
		SourceEventID: id, SourceRevision: 7, SourceETag: "sha256-source-etag",
		OccurredAt: occurredAt, UpdatedAt: occurredAt, OccurrenceQuality: "exact",
		Event: mobileSourceEvent{
			EventID: id, Kind: "present", StreamID: "//camera/motorcycle-zone/motorcycle/",
			Metadata: map[string]string{}, At: occurredAt, EMA: 0.8, Raw: 1, Sequence: 7, ConfigRev: "config-revision",
		},
	}
}

func assertMobileAPIError(t *testing.T, body []byte, code string) {
	t.Helper()
	var envelope struct {
		Error struct {
			Code string `json:"code"`
		} `json:"error"`
	}
	if err := json.Unmarshal(body, &envelope); err != nil {
		t.Fatal(err)
	}
	if envelope.Error.Code != code {
		t.Fatalf("error code=%q, want %q", envelope.Error.Code, code)
	}
}

// The verdict-confidence block rides inside interaction.evidence's nested
// verifier object and verifier.status keeps its three-value vocabulary, so the
// /api/v1 contract (and the iOS DescriptionVerifier enum) is unchanged.
func TestMobileEventsPassVerifierConfidenceThroughWithoutChangingTheStatusVocabulary(t *testing.T) {
	evidence := `{"schema":"swift-edge-vision.interaction-evidence/v1","verifier":{` +
		`"schema":"swift-edge-vision.interaction-verifier/v1","status":"unresolved","evidence":"direct","likelihood":0.6,` +
		`"p_direct":0.6,"escalated":true,"attempt_frames":[8,16],"verdict_confidence":"uncertain",` +
		`"effect":"post_alert_annotation_only","original_decision_unchanged":true}}`
	event := mobileSourceEvent{EventID: "e", Kind: "present", Metadata: map[string]string{
		"alert": "interaction_observed", "description": "A cover was lifted.",
		"verifier.status": "unresolved", "verifier.p_direct": "0.6", "verifier.verdict_confidence": "uncertain",
		"interaction.schema": "swift-edge-vision.interaction-evidence/v1", "interaction.evidence": evidence,
	}}
	description := mobileDescription(event)
	if description["verifier"] != "unresolved" || description["status"] != "ready" {
		t.Fatalf("description=%#v", description)
	}
	if _, leaked := description["p_direct"]; leaked {
		t.Fatalf("description gained fields: %#v", description)
	}
	got, ok := interactionEvidence(event.Metadata).(map[string]any)
	if !ok {
		t.Fatalf("interaction evidence missing")
	}
	verifier := got["verifier"].(map[string]any)
	if verifier["p_direct"] != 0.6 || verifier["escalated"] != true || verifier["verdict_confidence"] != "uncertain" ||
		len(verifier["attempt_frames"].([]any)) != 2 {
		t.Fatalf("verifier=%#v", verifier)
	}
	raw, err := json.Marshal(got)
	if err != nil || !strings.Contains(string(raw), `"attempt_frames":[8,16]`) {
		t.Fatalf("serialisation=%s err=%v", raw, err)
	}
	// Old records: no new fields, same output as before.
	old := mobileSourceEvent{Metadata: map[string]string{"alert": "interaction_observed", "description": "d", "verifier.status": "supported"}}
	if mobileDescription(old)["verifier"] != "supported" {
		t.Fatal("legacy verifier status changed")
	}
}
