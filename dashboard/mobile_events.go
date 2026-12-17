package main

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"math"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

const (
	mobileSourcePageSchema       = "swift-edge-vision.mobile-event-source-page/v1"
	mobileSourceDetailSchema     = "swift-edge-vision.mobile-event-source-detail/v1"
	mobileSourcePageMaxBytes     = 8 << 20
	mobileSourceDetailMaxBytes   = 16 << 20
	mobileEventContextMaxSeconds = 120
	// mobileEventClipMaxSeconds bounds an event clip range the mobile clip route
	// will serve: five minutes, so a long person or interaction episode stays
	// playable on the phone.
	mobileEventClipMaxSeconds = 300
)

// mobileEventsAPI is a non-persistent presentation adapter over the notifier's
// authoritative occurrence-ordered SQLite source. It owns the iOS DTO shape;
// it never hydrates or reconciles a second event database.
type mobileEventsAPI struct {
	enabled          bool
	sourceURL        *url.URL
	token            string
	client           *http.Client
	now              func() time.Time
	feedback         *mobileFeedbackAPI
	clipsEnabled     bool
	clipPlaybackBase *url.URL
	clipPinnedBase   *url.URL
	clipPath         string
	clipClient       *http.Client
	clipMaxBytes     int64
	// clipSlots bounds how many clips are buffered at once (each up to
	// clipMaxBytes in memory).
	clipSlots   chan struct{}
	clipTimeout time.Duration
}

type mobileSourcePage struct {
	Schema              string             `json:"schema"`
	RetentionGeneration int64              `json:"retention_generation"`
	NextCursor          *string            `json:"next_cursor"`
	Items               []mobileSourceItem `json:"items"`
}

type mobileSourceDetail struct {
	Schema      string             `json:"schema"`
	Event       mobileSourceItem   `json:"event"`
	Context     []mobileSourceItem `json:"context"`
	FSMEvidence json.RawMessage    `json:"fsm_evidence"`
}

type mobileSourceItem struct {
	Schema            string            `json:"schema"`
	EventKey          string            `json:"event_key"`
	SourceEventID     string            `json:"source_event_id"`
	SourceRevision    int64             `json:"source_revision"`
	SourceETag        string            `json:"source_etag"`
	OccurredAt        string            `json:"occurred_at"`
	UpdatedAt         string            `json:"updated_at"`
	OccurrenceQuality string            `json:"occurrence_quality"`
	Event             mobileSourceEvent `json:"event"`
}

type mobileSourceEvent struct {
	EventID   string            `json:"event_id"`
	Kind      string            `json:"kind"`
	StreamID  string            `json:"stream_id"`
	Metadata  map[string]string `json:"metadata"`
	At        string            `json:"at"`
	EMA       float64           `json:"ema"`
	Raw       float64           `json:"raw"`
	Sequence  uint64            `json:"sequence"`
	ConfigRev string            `json:"config_rev"`
}

type mobileProjectedEvent struct {
	summary    map[string]any
	source     mobileSourceItem
	occurredAt time.Time
}

func newMobileEventsAPI(enabled bool, sourceURL, token string) *mobileEventsAPI {
	parsed, err := url.Parse(sourceURL)
	if err != nil || parsed.Scheme == "" || parsed.Host == "" {
		parsed = nil
	}
	return &mobileEventsAPI{
		enabled: enabled, sourceURL: parsed, token: token,
		client: &http.Client{
			Timeout: 8 * time.Second,
			CheckRedirect: func(*http.Request, []*http.Request) error {
				return http.ErrUseLastResponse
			},
		},
		now: time.Now,
	}
}

func (a *mobileEventsAPI) serveEvents(w http.ResponseWriter, r *http.Request) {
	if !a.ready() {
		writeMobileError(w, http.StatusServiceUnavailable, "events_unavailable", true, "authoritative event history is not enabled")
		return
	}
	query, err := mobileEventPageQuery(r.URL.Query())
	if err != nil {
		writeMobileError(w, http.StatusBadRequest, "validation_failed", false, err.Error())
		return
	}
	var source mobileSourcePage
	status, err := a.getSourceJSON(r, a.sourceURL, query, mobileSourcePageMaxBytes, &source)
	if err != nil {
		a.writeSourceError(w, status, err, false)
		return
	}
	if source.Schema != mobileSourcePageSchema || source.RetentionGeneration < 1 || source.Items == nil {
		writeMobileError(w, http.StatusServiceUnavailable, "upstream_unavailable", true, "event source returned an invalid page")
		return
	}
	wantLimit, _ := strconv.Atoi(query.Get("limit"))
	if len(source.Items) > wantLimit || !validMobileNextCursor(source.NextCursor) {
		writeMobileError(w, http.StatusServiceUnavailable, "upstream_unavailable", true, "event source exceeded the requested page contract")
		return
	}
	items := make([]map[string]any, 0, len(source.Items))
	for _, item := range source.Items {
		projected, ok := a.projectSourceItem(item)
		if !ok {
			writeMobileError(w, http.StatusServiceUnavailable, "upstream_unavailable", true, "event source returned an invalid item")
			return
		}
		projected.summary["feedback"] = a.feedbackSummary(r, item.SourceEventID, item.SourceETag)
		items = append(items, projected.summary)
	}
	var emptyReason any
	if len(items) == 0 {
		emptyReason = "no_events"
	}
	response := map[string]any{
		"schema": "swift-edge-vision.event-page/v1", "next_cursor": source.NextCursor,
		"empty_reason": emptyReason, "items": items,
	}
	body, err := json.Marshal(response)
	if err != nil {
		writeMobileError(w, http.StatusInternalServerError, "internal", true, "event page could not be encoded")
		return
	}
	digest := sha256.Sum256(body)
	etag := `"events-` + hex.EncodeToString(digest[:16]) + `"`
	w.Header().Set("ETag", etag)
	if r.URL.Query().Get("cursor") == "" && r.Header.Get("If-None-Match") == etag {
		w.Header().Set("Cache-Control", "no-store")
		w.WriteHeader(http.StatusNotModified)
		return
	}
	writeMobileEventRawJSON(w, http.StatusOK, body)
}

func (a *mobileEventsAPI) serveEventDetail(w http.ResponseWriter, r *http.Request) {
	if !a.ready() {
		writeMobileError(w, http.StatusServiceUnavailable, "events_unavailable", true, "authoritative event history is not enabled")
		return
	}
	eventKey := r.PathValue("event_key")
	if !validMobileEventKey(eventKey) {
		writeMobileError(w, http.StatusBadRequest, "validation_failed", false, "event key is malformed")
		return
	}
	query, err := mobileEventContextQuery(r.URL.Query())
	if err != nil {
		writeMobileError(w, http.StatusBadRequest, "validation_failed", false, err.Error())
		return
	}
	detailURL := *a.sourceURL
	detailURL.Path = strings.TrimRight(detailURL.Path, "/") + "/" + eventKey
	var source mobileSourceDetail
	status, err := a.getSourceJSON(r, &detailURL, query, mobileSourceDetailMaxBytes, &source)
	if err != nil {
		a.writeSourceError(w, status, err, true)
		return
	}
	if source.Schema != mobileSourceDetailSchema || source.Event.EventKey != eventKey || len(source.Context) > 200 {
		writeMobileError(w, http.StatusServiceUnavailable, "upstream_unavailable", true, "event source returned invalid detail")
		return
	}
	projected, ok := a.projectSourceItem(source.Event)
	if !ok {
		writeMobileError(w, http.StatusServiceUnavailable, "upstream_unavailable", true, "event source returned an invalid item")
		return
	}
	timeline := make([]map[string]any, 0, len(source.Context))
	for _, contextItem := range source.Context {
		contextProjected, valid := a.projectSourceItem(contextItem)
		if !valid {
			continue
		}
		label, _ := contextProjected.summary["alert"].(string)
		if label == "" {
			label, _ = contextProjected.summary["kind"].(string)
		}
		timeline = append(timeline, map[string]any{
			"event_key": contextProjected.summary["event_key"], "event_id": contextProjected.summary["event_id"],
			"occurred_at": contextProjected.summary["occurred_at"], "category": contextProjected.summary["category"], "label": label,
		})
	}
	fsmEvidence := decodeOptionalObject(source.FSMEvidence)
	if fsmEvidence == nil {
		fsmEvidence = unavailableMobileFSMEvidence("Notifier did not provide valid event-time FSM evidence.")
	}
	feedback := a.currentFeedback(r, source.Event.SourceEventID)
	if feedback != nil {
		projected.summary["feedback"] = mobileFeedbackSummary(feedback, source.Event.SourceETag)
	}
	writeMobileJSON(w, http.StatusOK, map[string]any{
		"schema": "swift-edge-vision.event-detail/v1", "event": projected.summary,
		"fsm_evidence": fsmEvidence, "interaction_evidence": interactionEvidence(source.Event.Event.Metadata),
		"timeline": timeline, "feedback": feedback, "raw_metadata_url": "",
	})
}

func (a *mobileEventsAPI) feedbackSummary(r *http.Request, eventID, eventETag string) map[string]any {
	feedback := a.currentFeedback(r, eventID)
	if feedback == nil {
		return map[string]any{"status": "needs_review", "latest_feedback_id": nil}
	}
	return mobileFeedbackSummary(feedback, eventETag)
}

func mobileFeedbackSummary(feedback *mobileFeedbackResource, eventETag string) map[string]any {
	status := "reviewed"
	if feedback.Target.EventETag != eventETag {
		status = "conflict"
	}
	return map[string]any{"status": status, "latest_feedback_id": feedback.FeedbackID}
}

func (a *mobileEventsAPI) currentFeedback(r *http.Request, eventID string) *mobileFeedbackResource {
	if a == nil || a.feedback == nil {
		return nil
	}
	feedback, err := a.feedback.currentForEvent(r.Context(), eventID)
	if err != nil {
		// Feedback storage is deliberately not a read-path dependency. Bootstrap
		// reports its health independently while the event remains reviewable.
		return nil
	}
	return feedback
}

func (a *mobileEventsAPI) ready() bool {
	return a != nil && a.enabled && a.sourceURL != nil && validPrivateSourceToken(a.token)
}

func (a *mobileEventsAPI) projectSourceItem(source mobileSourceItem) (mobileProjectedEvent, bool) {
	projected, ok := projectMobileSourceItem(source)
	if !ok {
		return mobileProjectedEvent{}, false
	}
	projected.summary["clip"] = a.mobileEventClipProjection(source.EventKey, source.Event.Metadata)
	return projected, true
}

func (a *mobileEventsAPI) getSourceJSON(r *http.Request, target *url.URL, query url.Values, maxBytes int64, result any) (int, error) {
	upstream := *target
	upstream.RawQuery = query.Encode()
	request, err := http.NewRequestWithContext(r.Context(), http.MethodGet, upstream.String(), nil)
	if err != nil {
		return 0, err
	}
	request.Header.Set("Authorization", "Bearer "+a.token)
	response, err := a.client.Do(request)
	if err != nil {
		return 0, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		_, _ = io.Copy(io.Discard, io.LimitReader(response.Body, 64<<10))
		return response.StatusCode, fmt.Errorf("source status %d", response.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(response.Body, maxBytes+1))
	if err != nil {
		return response.StatusCode, err
	}
	if int64(len(body)) > maxBytes {
		return response.StatusCode, fmt.Errorf("source response exceeds byte limit")
	}
	if err := json.Unmarshal(body, result); err != nil {
		return response.StatusCode, err
	}
	return response.StatusCode, nil
}

func (a *mobileEventsAPI) writeSourceError(w http.ResponseWriter, status int, _ error, detail bool) {
	switch status {
	case http.StatusBadRequest:
		writeMobileError(w, http.StatusBadRequest, "validation_failed", false, "event request is invalid")
	case http.StatusGone:
		writeMobileError(w, http.StatusGone, "cursor_expired", false, "event page cursor expired")
	case http.StatusNotFound:
		if detail {
			writeMobileError(w, http.StatusNotFound, "not_found", false, "event is no longer retained")
		} else {
			writeMobileError(w, http.StatusServiceUnavailable, "upstream_unavailable", true, "event source route is unavailable")
		}
	default:
		writeMobileError(w, http.StatusServiceUnavailable, "upstream_unavailable", true, "event history is temporarily unavailable")
	}
}

func mobileEventPageQuery(values url.Values) (url.Values, error) {
	for key := range values {
		if key != "limit" && key != "cursor" && key != "alert_only" {
			return nil, fmt.Errorf("unsupported query parameter %q", key)
		}
	}
	limit, err := mobilePageLimit(values.Get("limit"))
	if err != nil {
		return nil, err
	}
	query := url.Values{"limit": {strconv.Itoa(limit)}}
	if cursor := values.Get("cursor"); cursor != "" {
		if len(cursor) > 2048 {
			return nil, fmt.Errorf("cursor is too long")
		}
		query.Set("cursor", cursor)
	}
	if raw := values.Get("alert_only"); raw != "" {
		if _, err := strconv.ParseBool(raw); err != nil {
			return nil, fmt.Errorf("alert_only must be true or false")
		}
		query.Set("alert_only", raw)
	}
	return query, nil
}

func mobileEventContextQuery(values url.Values) (url.Values, error) {
	query := url.Values{}
	for key := range values {
		if key != "context_before_s" && key != "context_after_s" {
			return nil, fmt.Errorf("unsupported query parameter %q", key)
		}
	}
	for _, key := range []string{"context_before_s", "context_after_s"} {
		raw := values.Get(key)
		if raw == "" {
			raw = strconv.Itoa(mobileEventContextMaxSeconds)
		}
		seconds, err := strconv.Atoi(raw)
		if err != nil || seconds < 0 || seconds > mobileEventContextMaxSeconds {
			return nil, fmt.Errorf("%s must be between 0 and %d", key, mobileEventContextMaxSeconds)
		}
		query.Set(key, strconv.Itoa(seconds))
	}
	return query, nil
}

func projectMobileSourceItem(source mobileSourceItem) (mobileProjectedEvent, bool) {
	if source.Schema != "swift-edge-vision.history-v2-item/v1" || source.EventKey == "" || source.SourceEventID == "" || source.SourceETag == "" || source.SourceRevision < 1 {
		return mobileProjectedEvent{}, false
	}
	decodedKey, err := base64.RawURLEncoding.Strict().DecodeString(source.EventKey)
	if err != nil || string(decodedKey) != source.SourceEventID || source.Event.EventID != source.SourceEventID {
		return mobileProjectedEvent{}, false
	}
	occurredAt, err := time.Parse(time.RFC3339Nano, source.OccurredAt)
	if err != nil {
		return mobileProjectedEvent{}, false
	}
	eventAt, err := time.Parse(time.RFC3339Nano, source.Event.At)
	if err != nil || !eventAt.Equal(occurredAt) {
		return mobileProjectedEvent{}, false
	}
	updatedAt, err := time.Parse(time.RFC3339Nano, source.UpdatedAt)
	if err != nil || updatedAt.Before(occurredAt) {
		return mobileProjectedEvent{}, false
	}
	if source.OccurrenceQuality != "exact" && source.OccurrenceQuality != "legacy_fallback" {
		return mobileProjectedEvent{}, false
	}
	if source.Event.Metadata == nil {
		source.Event.Metadata = map[string]string{}
	}
	cameraID, zoneID, objectClass := mobileStreamIdentity(source.Event.StreamID)
	alert := source.Event.Metadata["alert"]
	summary := map[string]any{
		"schema": "swift-edge-vision.event-summary/v1", "event_key": source.EventKey,
		"event_id": source.SourceEventID, "etag": source.SourceETag, "revision": source.SourceRevision,
		"occurred_at": mobileTimestamp(occurredAt), "updated_at": mobileTimestamp(updatedAt),
		"occurrence_quality": source.OccurrenceQuality, "category": mobileCategory(source.Event),
		"kind": source.Event.Kind, "alert": nullableString(alert),
		"stream":      map[string]any{"camera_id": cameraID, "zone_id": zoneID, "object_class": objectClass, "sequence": source.Event.Sequence, "config_rev": source.Event.ConfigRev},
		"description": mobileDescription(source.Event), "clip": mobileEventClip(source.Event.Metadata),
		"feedback": map[string]any{"status": "needs_review", "latest_feedback_id": nil},
	}
	return mobileProjectedEvent{summary: summary, source: source, occurredAt: occurredAt}, true
}

func mobileDescription(event mobileSourceEvent) map[string]any {
	metadata := event.Metadata
	text := strings.TrimSpace(metadata["description"])
	status := metadata["description.status"]
	switch {
	case text != "":
		status = "ready"
	case status == "pending" || status == "retryable" || status == "failed":
	case status == "unavailable":
		status = "unavailable"
	case mobileExpectsDescription(event):
		status = "pending"
	default:
		status = "unavailable"
	}
	verifier := metadata["verifier.status"]
	if verifier == "" {
		verifier = metadata["vlm_alert_validity"]
	}
	if verifier == "" {
		verifier = "not_run"
	}
	return map[string]any{
		"status": status, "text": nullableString(text),
		"assessment": mobileTamperAssessment(metadata), "verifier": verifier,
	}
}

func mobileTamperAssessment(metadata map[string]string) any {
	evidence := metadata["vlm_tamper_evidence"]
	probability, err := strconv.ParseFloat(metadata["vlm_tamper_likelihood"], 64)
	if err != nil || math.IsNaN(probability) || math.IsInf(probability, 0) || probability < 0 || probability > 1 {
		return nil
	}
	label := "possible"
	switch evidence {
	case "direct":
		label = "likely"
	case "none":
		label = "unlikely"
	case "ambiguous":
	default:
		return nil
	}
	return map[string]any{"tamper_label": label, "tamper_probability": probability, "evidence": []string{evidence}}
}

func mobileEventClip(metadata map[string]string) map[string]any {
	missing := func() map[string]any {
		return map[string]any{"status": "missing", "playback_url": nil, "duration_seconds": nil, "partial": false}
	}
	if metadata["clip.gap"] == "true" {
		return map[string]any{"status": "gap", "playback_url": nil, "duration_seconds": nil, "partial": false}
	}
	start, startErr := time.Parse(time.RFC3339, metadata["clip.t1"])
	end, endErr := time.Parse(time.RFC3339, metadata["clip.t2"])
	if startErr != nil || endErr != nil || !end.After(start) || end.Sub(start) > mobileEventClipMaxSeconds*time.Second {
		return missing()
	}
	// Clip metadata can be valid before the bounded mobile playback route is
	// enabled. Do not leak the dashboard's generic /clips/get URL to native
	// clients: the current client does not consume bootstrap capabilities yet
	// and would otherwise download from that weaker, unqualified boundary.
	// The event-key clip route will promote this to ready/partial and supply its
	// own playback URL once it enforces the mobile duration and byte limits.
	return map[string]any{
		"status": "pending", "playback_url": nil,
		"duration_seconds": end.Sub(start).Seconds(), "partial": false,
	}
}

func mobileExpectsDescription(event mobileSourceEvent) bool {
	switch event.Metadata["alert"] {
	case "person_at_bike", "tamper_posture", "interaction_observed":
		return true
	}
	return event.Kind == "gone" && event.Metadata["clip.t1"] != ""
}

func interactionEvidence(metadata map[string]string) any {
	if metadata["interaction.schema"] == "" {
		return nil
	}
	raw := []byte(metadata["interaction.evidence"])
	return decodeOptionalObject(raw)
}

func decodeOptionalObject(raw []byte) any {
	if len(raw) == 0 || !json.Valid(raw) {
		return nil
	}
	var value map[string]any
	if err := json.Unmarshal(raw, &value); err != nil || value == nil {
		return nil
	}
	return value
}

func unavailableMobileFSMEvidence(reason string) map[string]any {
	return map[string]any{
		"quality": "unavailable", "captured_at": nil, "reconstruction_window": nil,
		"reason": reason, "bike": nil, "person": nil, "shadow": nil, "zone_spec_sha256": nil,
	}
}

func mobileStreamIdentity(streamID string) (cameraID, zoneID, objectClass string) {
	parts := strings.Split(strings.Trim(streamID, "/"), "/")
	if len(parts) > 0 {
		cameraID = parts[0]
	}
	if len(parts) > 1 {
		zoneID = parts[1]
	}
	if len(parts) > 2 {
		objectClass = parts[2]
	}
	return cameraID, zoneID, objectClass
}

func mobileCategory(event mobileSourceEvent) string {
	alert := event.Metadata["alert"]
	switch {
	case alert == "interaction_observed":
		return "interaction"
	case strings.HasPrefix(alert, "camera_feed_"):
		return "camera_feed"
	case strings.HasPrefix(alert, "camera_") || strings.Contains(event.StreamID, "/camera/"):
		return "camera_scene"
	case strings.Contains(event.StreamID, "/motorcycle/") && event.Kind == "gone":
		return "departure_return"
	case strings.Contains(event.StreamID, "/person/") || strings.Contains(event.StreamID, "/motorcycle/"):
		return "presence"
	default:
		return "other"
	}
}

func validMobileEventKey(value string) bool {
	if value == "" || len(value) > 512 {
		return false
	}
	decoded, err := base64.RawURLEncoding.Strict().DecodeString(value)
	return err == nil && len(decoded) > 0 && base64.RawURLEncoding.EncodeToString(decoded) == value
}

func validMobileNextCursor(cursor *string) bool {
	return cursor == nil || (*cursor != "" && len(*cursor) <= 2048)
}

func mobileTimestamp(t time.Time) string {
	return t.Format("2006-01-02T15:04:05.000Z07:00")
}

func mobilePageLimit(raw string) (int, error) {
	if raw == "" {
		return 50, nil
	}
	limit, err := strconv.Atoi(raw)
	if err != nil || limit < 1 || limit > 100 {
		return 0, fmt.Errorf("limit must be between 1 and 100")
	}
	return limit, nil
}

func nullableString(value string) any {
	if value == "" {
		return nil
	}
	return value
}

func writeMobileJSON(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Pragma", "no-cache")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(body)
}

func writeMobileEventRawJSON(w http.ResponseWriter, status int, body []byte) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Pragma", "no-cache")
	w.WriteHeader(status)
	_, _ = w.Write(append(body, '\n'))
}

func writeMobileError(w http.ResponseWriter, status int, code string, retryable bool, message string) {
	writeMobileJSON(w, status, map[string]any{
		"schema": "swift-edge-vision.error/v1",
		"error":  map[string]any{"code": code, "message": message, "retryable": retryable, "request_id": mobileRequestID()},
	})
}

func mobileRequestID() string {
	var bytes [12]byte
	if _, err := rand.Read(bytes[:]); err == nil {
		return base64.RawURLEncoding.EncodeToString(bytes[:])
	}
	digest := sha256.Sum256([]byte(strconv.FormatInt(time.Now().UnixNano(), 10)))
	return base64.RawURLEncoding.EncodeToString(digest[:12])
}
