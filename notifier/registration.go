// registration.go — the notifier half of the scene registrar's pushes.
//
// The scene registrar is a separate service that re-registers the zone spec
// after the camera moves. It is not part of this repository yet; without it
// nothing is ever published on the topic below and this file stays idle.
//
// The registrar holds no ntfy topic. It publishes its status document as
// retained JSON on <MQTT_TOPIC_PREFIX>/state/registration, and the notifier
// decides what to push. This file:
//
//   - decodes that document tolerantly (unknown fields ignored, missing
//     optional fields fine; a malformed message is logged and counted);
//   - keeps the latest document in memory and serves it read-only on
//     GET /api/registration/status, with Prometheus metrics;
//   - derives pushes from markers the registrar's RegistrarMachine already
//     writes into the document, so the notifier runs no second timer:
//     failure / reminder: incident.last_failure_push changed. The machine
//     sets it only after the quick attempts are used up (or for a manual
//     run), then again every renotify interval while the incident stays
//     open. The text comes from last_result.
//     fixed / refreshed: last_result is a fixed/refreshed outcome of an
//     auto or manual run with a newer `at`.
//   - pushes only when the document's mode is exactly "active" AND
//     REGISTRATION_PUSH_ENABLED is set. Everything else is recorded only.
//
// Dedupe: the push keys (last_failure_push and last_result.at) are monotonic
// watermarks persisted atomically beside the state checkpoint, so a retained
// document re-delivered after a broker reconnect or a notifier restart never
// pushes twice, and an older document can never push after a newer one.
// Keys are consumed even when the push is suppressed (shadow mode, switch
// off), so turning the switch on later cannot replay an old incident.
//
// Isolation: the MQTT callback only copies the payload into a bounded inbox;
// decoding, persistence and the ntfy POST run on this monitor's goroutine and
// per-push goroutines (the same fire-and-forget shape as the scene and feed
// pushes), never on the detections frame path.
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"

	ntfysink "github.com/mihai-chiorean/dwellfsm/sinks/ntfy"
	"github.com/mihai-chiorean/watchfuleye/notifier/restartcheckpoint"
)

const (
	// registrationModeActive is the only mode value that may push. Absent,
	// "shadow", today's Swift "publish", or anything else records only.
	registrationModeActive = "active"

	registrationMaxPayloadBytes = 64 << 10
	registrationInboxCapacity   = 32
	registrationPushTimeout     = 5 * time.Second
	// registrationPushMaxEventAge bounds how old a push-worthy event may be
	// when the notifier first sees it. It protects a fresh notifier (no
	// persisted state) from pushing a retained incident that is days old; the
	// registrar's own daily reminder covers anything missed.
	registrationPushMaxEventAge = time.Hour

	defaultRegistrationStaleAfter = time.Hour
	defaultRegistrationStatePath  = "/data/notifier/registration-push-v1.json"
	registrationStateSchema       = "swift-edge-vision.notifier.registration-push/v1"
)

func (c config) mqttRegistrationTopic() string { return c.MQTTTopicPrefix + "/state/registration" }

// Push kinds, suppression reasons, derived states and modes are fixed sets so
// the metrics have bounded cardinality.
const (
	registrationKindFailure = iota
	registrationKindReminder
	registrationKindFixed
	registrationKindRefreshed
	registrationKindCount
)

var registrationKindNames = [registrationKindCount]string{"failure", "reminder", "fixed", "refreshed"}

const (
	registrationSuppressModeNotActive = iota
	registrationSuppressDisabled
	registrationSuppressTooOld
	registrationSuppressRepeat
	registrationSuppressOutOfOrder
	registrationSuppressSuperseded
	registrationSuppressCount
)

var registrationSuppressNames = [registrationSuppressCount]string{
	"mode_not_active", "disabled", "too_old", "repeat", "out_of_order", "superseded",
}

const (
	registrationStateUnknown = iota
	registrationStateOK
	registrationStateIncident
	registrationStateNeedsAttention
	registrationStateRepaired
	registrationStateCount
)

var registrationStateNames = [registrationStateCount]string{"unknown", "ok", "incident", "needs_attention", "repaired"}

const (
	registrationModeAbsent = iota
	registrationModeIndexActive
	registrationModeShadow
	registrationModeOther
	registrationModeCount
)

var registrationModeNames = [registrationModeCount]string{"absent", "active", "shadow", "other"}

// --- wire document ---------------------------------------------------------

// registrationTime is a status-document timestamp. The registrar writes
// `2026-12-01T10:00:00+00:00`; RFC 3339 with `Z` or fractional seconds also
// parses. A JSON null leaves the pointer field nil without calling this.
type registrationTime struct{ time.Time }

func (t *registrationTime) UnmarshalJSON(data []byte) error {
	var s string
	if err := json.Unmarshal(data, &s); err != nil {
		return fmt.Errorf("timestamp: %w", err)
	}
	parsed, err := time.Parse(time.RFC3339, s)
	if err != nil {
		return fmt.Errorf("timestamp %q: %w", s, err)
	}
	t.Time = parsed.UTC()
	return nil
}

func (t *registrationTime) value() time.Time {
	if t == nil {
		return time.Time{}
	}
	return t.Time
}

type registrationIncident struct {
	Since           *registrationTime `json:"since"`
	Attempts        int               `json:"attempts"`
	LastAttempt     *registrationTime `json:"last_attempt"`
	Notified        bool              `json:"notified"`
	LastFailurePush *registrationTime `json:"last_failure_push"`
	LastPushKind    string            `json:"last_push_kind"`
}

type registrationResultDetail struct {
	BikeCheck string `json:"bike_check"`
}

type registrationResult struct {
	Outcome  string                   `json:"outcome"`
	Reason   string                   `json:"reason"`
	Trigger  string                   `json:"trigger"`
	Revision *int                     `json:"revision"`
	Move     *string                  `json:"move"`
	Detail   registrationResultDetail `json:"detail"`
	At       *registrationTime        `json:"at"`
}

// registrationDocument is the subset of the registrar's StatusDocument the
// notifier reads. Every field is optional here; the raw bytes are what the
// API serves, so fields this struct does not name still reach readers.
type registrationDocument struct {
	Running    bool                   `json:"running"`
	Incident   *registrationIncident  `json:"incident"`
	LastResult *registrationResult    `json:"last_result"`
	Revision   *int                   `json:"revision"`
	Mode       *string                `json:"mode"`
	Busy       bool                   `json:"busy"`
	Registrar  *registrationRegistrar `json:"registrar"`
}

// registrationRegistrar is the part of the scene-registrar's `registrar`
// object the notifier reads: the spec file it sees (zonenudge.go). Older
// registrars omit it.
type registrationRegistrar struct {
	Spec *registrationSpecInfo `json:"spec"`
}

type registrationSpecInfo struct {
	Revision   int    `json:"revision"`
	FileSHA256 string `json:"file_sha256"`
}

var errRegistrationPayload = errors.New("registration status payload")

func decodeRegistrationDocument(payload []byte) (*registrationDocument, error) {
	if len(payload) > registrationMaxPayloadBytes {
		return nil, fmt.Errorf("%w: %d bytes exceeds %d", errRegistrationPayload, len(payload), registrationMaxPayloadBytes)
	}
	trimmed := bytes.TrimSpace(payload)
	if len(trimmed) == 0 || trimmed[0] != '{' {
		return nil, fmt.Errorf("%w: not a JSON object", errRegistrationPayload)
	}
	var doc registrationDocument
	if err := json.Unmarshal(trimmed, &doc); err != nil {
		return nil, fmt.Errorf("%w: %w", errRegistrationPayload, err)
	}
	if doc.Incident != nil && doc.Incident.Since == nil {
		return nil, fmt.Errorf("%w: incident without since", errRegistrationPayload)
	}
	if r := doc.LastResult; r != nil && (r.At == nil || r.Outcome == "") {
		return nil, fmt.Errorf("%w: last_result without outcome or at", errRegistrationPayload)
	}
	return &doc, nil
}

func (d *registrationDocument) mode() string {
	if d == nil || d.Mode == nil {
		return ""
	}
	return *d.Mode
}

func registrationModeIndex(doc *registrationDocument) int {
	if doc == nil || doc.Mode == nil {
		return registrationModeAbsent
	}
	switch *doc.Mode {
	case registrationModeActive:
		return registrationModeIndexActive
	case "shadow":
		return registrationModeShadow
	default:
		return registrationModeOther
	}
}

// registrationStateIndex condenses the document into one bounded state.
func registrationStateIndex(doc *registrationDocument) int {
	switch {
	case doc == nil:
		return registrationStateUnknown
	case doc.Incident == nil:
		return registrationStateOK
	case doc.Incident.LastPushKind == "failure":
		return registrationStateNeedsAttention
	case doc.Incident.LastPushKind == "fixed" || doc.Incident.LastPushKind == "refreshed":
		return registrationStateRepaired
	default:
		return registrationStateIncident
	}
}

// --- push decisions --------------------------------------------------------

// registrationPushState is the persisted dedupe record. Times are the
// document's own event times, never the notifier's clock.
type registrationPushState struct {
	Schema string `json:"schema"`
	// LastFailurePush is the newest incident.last_failure_push consumed.
	LastFailurePush time.Time `json:"last_failure_push,omitzero"`
	// FailureIncidentSince is the incident that LastFailurePush belonged to,
	// so a later marker in the same incident is a reminder.
	FailureIncidentSince time.Time `json:"failure_incident_since,omitzero"`
	// LastSuccessAt is the newest fixed/refreshed last_result.at consumed.
	LastSuccessAt time.Time `json:"last_success_at,omitzero"`
	// SuccessIncidentSince and SuccessFailureMarker describe the last success
	// actually pushed: another automatic success in the same incident with no
	// failure push in between is not repeated (RegistrarMachine's rule).
	SuccessIncidentSince time.Time `json:"success_incident_since,omitzero"`
	SuccessFailureMarker time.Time `json:"success_failure_marker,omitzero"`
}

type registrationPush struct {
	kind    int
	eventAt time.Time
	message ntfysink.Message
}

type registrationSuppression struct {
	kind   int
	reason int
}

type registrationDecision struct {
	pushes     []registrationPush
	suppressed []registrationSuppression
	state      registrationPushState
	changed    bool
}

type registrationPolicy struct {
	pushEnabled bool
	maxEventAge time.Duration
	clickURL    string
}

// decide is pure: the same document, state, time and policy always give the
// same pushes. It never reads a clock or touches I/O.
func (p registrationPolicy) decide(doc *registrationDocument, prev registrationPushState, now time.Time) registrationDecision {
	d := registrationDecision{state: prev}
	gate := func(eventAt time.Time) (int, bool) {
		switch {
		case doc.mode() != registrationModeActive:
			return registrationSuppressModeNotActive, true
		case !p.pushEnabled:
			return registrationSuppressDisabled, true
		case p.maxEventAge > 0 && now.Sub(eventAt) > p.maxEventAge:
			return registrationSuppressTooOld, true
		}
		return 0, false
	}

	var failure *registrationPush
	if inc := doc.Incident; inc != nil && inc.LastFailurePush != nil {
		at := inc.LastFailurePush.Time
		since := inc.Since.value()
		switch {
		case !prev.LastFailurePush.IsZero() && at.Equal(prev.LastFailurePush):
			// Already consumed: a retained re-delivery or an unrelated update.
		case at.Before(prev.LastFailurePush):
			d.suppressed = append(d.suppressed, registrationSuppression{registrationKindFailure, registrationSuppressOutOfOrder})
		default:
			kind := registrationKindFailure
			manual := doc.LastResult != nil && doc.LastResult.Trigger == "manual"
			if !prev.LastFailurePush.IsZero() && prev.FailureIncidentSince.Equal(since) && !manual {
				kind = registrationKindReminder
			}
			d.state.LastFailurePush = at
			d.state.FailureIncidentSince = since
			d.changed = true
			if reason, blocked := gate(at); blocked {
				d.suppressed = append(d.suppressed, registrationSuppression{kind, reason})
			} else {
				failure = &registrationPush{kind: kind, eventAt: at, message: p.failureMessage(doc, manual)}
			}
		}
	}

	if r := doc.LastResult; r != nil && (r.Outcome == "fixed" || r.Outcome == "refreshed") && r.Trigger != "refresh" {
		at := r.At.Time
		kind := registrationKindFixed
		if r.Outcome == "refreshed" {
			kind = registrationKindRefreshed
		}
		switch {
		case !prev.LastSuccessAt.IsZero() && at.Equal(prev.LastSuccessAt):
			// Already consumed.
		case at.Before(prev.LastSuccessAt):
			d.suppressed = append(d.suppressed, registrationSuppression{kind, registrationSuppressOutOfOrder})
		default:
			d.state.LastSuccessAt = at
			d.changed = true
			var since, marker time.Time
			if doc.Incident != nil {
				since = doc.Incident.Since.value()
				marker = doc.Incident.LastFailurePush.value()
			}
			repeat := r.Trigger == "auto" && doc.Incident != nil && !prev.SuccessIncidentSince.IsZero() &&
				prev.SuccessIncidentSince.Equal(since) && prev.SuccessFailureMarker.Equal(marker)
			if reason, blocked := gate(at); blocked {
				d.suppressed = append(d.suppressed, registrationSuppression{kind, reason})
			} else if repeat {
				d.suppressed = append(d.suppressed, registrationSuppression{kind, registrationSuppressRepeat})
			} else {
				// A success at or after the failure marker settles the incident:
				// do not send the stale "not fixed" alongside it.
				if failure != nil && !failure.eventAt.After(at) {
					d.suppressed = append(d.suppressed, registrationSuppression{failure.kind, registrationSuppressSuperseded})
					failure = nil
				}
				d.state.SuccessIncidentSince = since
				d.state.SuccessFailureMarker = marker
				d.pushes = append(d.pushes, registrationPush{kind: kind, eventAt: at, message: p.successMessage(r)})
			}
		}
	}
	if failure != nil {
		d.pushes = append([]registrationPush{*failure}, d.pushes...)
	}
	return d
}

func registrationRevisionText(rev *int) string {
	if rev == nil {
		return "None" // the registrar prints the same for a missing revision
	}
	return strconv.Itoa(*rev)
}

// successMessage mirrors the registrar's own success wording.
func (p registrationPolicy) successMessage(r *registrationResult) ntfysink.Message {
	if r.Outcome == "fixed" {
		body := fmt.Sprintf("%s. Zones re-registered (revision %s); alerts are back on. %s",
			r.Reason, registrationRevisionText(r.Revision), r.Detail.BikeCheck)
		return ntfysink.Message{
			Title: "Camera moved — fixed", Body: strings.TrimSpace(body),
			Priority: "default", Tags: "white_check_mark,camera", Click: p.clickURL,
		}
	}
	return ntfysink.Message{
		Title: "Camera landmarks refreshed",
		Body: fmt.Sprintf("The camera did not move; landmark images were refreshed for the current light "+
			"(revision %s). Alerts are back on.", registrationRevisionText(r.Revision)),
		Priority: "default", Tags: "white_check_mark,camera", Click: p.clickURL,
	}
}

// failureMessage mirrors the registrar's own failure wording. The document
// does not carry the slow-retry interval, so the automatic note says only
// "still retrying".
func (p registrationPolicy) failureMessage(doc *registrationDocument, manual bool) ntfysink.Message {
	inc := doc.Incident
	r := doc.LastResult
	title := "Camera moved — not fixed"
	if r != nil && r.Move != nil && *r.Move == "none" {
		title = "Camera landmarks — not fixed"
	}
	note := ""
	if !manual {
		hours := inc.LastFailurePush.Sub(inc.Since.Time).Hours()
		note = fmt.Sprintf("Paused for %.0f h after %d automatic attempts; still retrying.", hours, inc.Attempts)
	}
	var body string
	switch {
	case r == nil || r.At.Before(inc.Since.Time):
		body = "Alerts stay paused. The camera's zones could not be re-registered. " + note
	case r.Outcome == "not_needed":
		body = fmt.Sprintf("Alerts stay paused. The registrar found nothing to repair: %s. "+
			"The detector still reports the scene as not valid. %s", r.Reason, note)
	default:
		body = fmt.Sprintf("Alerts stay paused. Repair failed: %s. %s", r.Reason, note)
	}
	return ntfysink.Message{
		Title: title, Body: strings.TrimSpace(body),
		Priority: "high", Tags: "warning,camera", Click: p.clickURL,
	}
}

// --- persistence -------------------------------------------------------------

func loadRegistrationPushState(path string) (registrationPushState, error) {
	empty := registrationPushState{Schema: registrationStateSchema}
	if path == "" {
		return empty, nil
	}
	f, err := os.Open(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return empty, nil
		}
		return empty, err
	}
	defer f.Close()
	raw, err := io.ReadAll(io.LimitReader(f, registrationMaxPayloadBytes+1))
	if err != nil {
		return empty, err
	}
	if len(raw) > registrationMaxPayloadBytes {
		return empty, errors.New("registration push state exceeds size cap")
	}
	var st registrationPushState
	if err := json.Unmarshal(raw, &st); err != nil {
		return empty, fmt.Errorf("decode registration push state: %w", err)
	}
	if st.Schema != registrationStateSchema {
		return empty, fmt.Errorf("registration push state schema %q", st.Schema)
	}
	return st, nil
}

// saveRegistrationPushState reuses the state checkpoint's atomic writer
// (temp file, fsync, rename, directory fsync). The record lives in its own
// file because the checkpoint is discarded after 15 s and on any config or
// zone-spec change, and dedupe keys must outlive both.
func saveRegistrationPushState(path string, st registrationPushState) error {
	if path == "" {
		return nil
	}
	st.Schema = registrationStateSchema
	raw, err := json.Marshal(st)
	if err != nil {
		return err
	}
	return restartcheckpoint.SaveAtomic(path, raw)
}

// --- monitor -------------------------------------------------------------------

type registrationEmitter func(context.Context, ntfysink.Message) error

func newRegistrationNtfyEmitter(cfg config) registrationEmitter {
	client := ntfysink.NewClient(nil, strings.TrimRight(cfg.NtfyBaseURL, "/"), cfg.NtfyTopic, registrationPushTimeout)
	return func(ctx context.Context, m ntfysink.Message) error {
		_, err := client.Publish(ctx, m)
		return err
	}
}

type registrationPushRecord struct {
	Kind    string    `json:"kind"`
	Title   string    `json:"title"`
	EventAt time.Time `json:"event_at"`
	SentAt  time.Time `json:"sent_at"`
	Error   string    `json:"error,omitempty"`
}

type registrationMonitor struct {
	log        *slog.Logger
	metrics    *notifierMetrics
	emit       registrationEmitter
	now        func() time.Time
	policy     registrationPolicy
	topic      string
	subscribed bool
	staleAfter time.Duration
	statePath  string
	startedAt  time.Time
	// zoneNudger, when set, reloads the zone spec as soon as a document
	// reports a different one (zonenudge.go). It never blocks.
	zoneNudger *zoneReloadNudger

	inbox chan []byte
	sends sync.WaitGroup

	mu         sync.Mutex
	raw        json.RawMessage
	doc        *registrationDocument
	receivedAt time.Time
	pushState  registrationPushState
	lastPush   *registrationPushRecord
}

type registrationMonitorOptions struct {
	pushEnabled bool
	subscribed  bool
	staleAfter  time.Duration
	statePath   string
	clickURL    string
}

func newRegistrationMonitor(log *slog.Logger, topic string, opts registrationMonitorOptions, metrics *notifierMetrics, emit registrationEmitter, now func() time.Time) *registrationMonitor {
	if now == nil {
		now = time.Now
	}
	if opts.staleAfter <= 0 {
		opts.staleAfter = defaultRegistrationStaleAfter
	}
	m := &registrationMonitor{
		log: log, metrics: metrics, emit: emit, now: now,
		policy:     registrationPolicy{pushEnabled: opts.pushEnabled, maxEventAge: registrationPushMaxEventAge, clickURL: opts.clickURL},
		topic:      topic,
		subscribed: opts.subscribed,
		staleAfter: opts.staleAfter,
		statePath:  opts.statePath,
		startedAt:  now(),
		inbox:      make(chan []byte, registrationInboxCapacity),
	}
	st, err := loadRegistrationPushState(opts.statePath)
	if err != nil {
		// Start empty; registrationPushMaxEventAge keeps an old retained
		// incident from pushing again.
		log.Warn("registration_push_state_not_loaded", "path", opts.statePath, "err", err.Error())
	}
	m.pushState = st
	if metrics != nil {
		metrics.registrationStartNano.Store(m.startedAt.UnixNano())
		metrics.registrationStaleAfterNano.Store(int64(opts.staleAfter))
		metrics.registrationPushEnabled.Store(int64(boolMetric(opts.pushEnabled)))
	}
	return m
}

// offer is the MQTT callback hook: copy and hand off, never block.
func (m *registrationMonitor) offer(payload []byte) {
	cp := append([]byte(nil), payload...)
	select {
	case m.inbox <- cp:
	default:
		if m.metrics != nil {
			m.metrics.registrationDropped.Add(1)
		}
		m.log.Warn("registration_status_dropped", "reason", "inbox_full")
	}
}

func (m *registrationMonitor) run(ctx context.Context) {
	for {
		select {
		case <-ctx.Done():
			return
		case payload := <-m.inbox:
			m.handle(payload)
		}
	}
}

// handle processes one delivered status document. It is called sequentially
// (run's goroutine, or a test).
func (m *registrationMonitor) handle(payload []byte) {
	now := m.now()
	if m.metrics != nil {
		m.metrics.registrationMessages.Add(1)
	}
	doc, err := decodeRegistrationDocument(payload)
	if err != nil {
		if m.metrics != nil {
			m.metrics.registrationDecodeErrors.Add(1)
		}
		m.log.Warn("registration_status_decode_failed", "topic", m.topic, "bytes", len(payload), "err", err.Error())
		return
	}

	m.mu.Lock()
	m.raw = json.RawMessage(bytes.TrimSpace(payload))
	m.doc = doc
	m.receivedAt = now
	decision := m.policy.decide(doc, m.pushState, now)
	m.pushState = decision.state
	m.mu.Unlock()

	if m.metrics != nil {
		m.metrics.registrationLastMessageNano.Store(now.UnixNano())
		m.metrics.registrationState.Store(int64(registrationStateIndex(doc)))
		m.metrics.registrationMode.Store(int64(registrationModeIndex(doc)))
		for _, s := range decision.suppressed {
			m.metrics.registrationSuppressed[s.reason].Add(1)
		}
	}
	for _, s := range decision.suppressed {
		m.log.Info("registration_push_suppressed", "kind", registrationKindNames[s.kind],
			"reason", registrationSuppressNames[s.reason], "mode", doc.mode())
	}
	// Persist before sending: a crash between the two loses one push (the
	// registrar's reminder repeats a failure) rather than duplicating it.
	if decision.changed {
		if err := saveRegistrationPushState(m.statePath, decision.state); err != nil {
			m.log.Warn("registration_push_state_save_failed", "path", m.statePath, "err", err.Error())
		}
	}
	for _, p := range decision.pushes {
		m.send(p)
	}
	if target, ok := registrationSpecTarget(doc); ok {
		m.zoneNudger.nudge(target)
	}
}

func (m *registrationMonitor) send(p registrationPush) {
	kind := registrationKindNames[p.kind]
	m.log.Info("registration_push_sending", "kind", kind, "title", p.message.Title, "event_at", p.eventAt)
	if m.emit == nil {
		return
	}
	m.sends.Add(1)
	go func() {
		defer m.sends.Done()
		ctx, cancel := context.WithTimeout(context.Background(), registrationPushTimeout)
		defer cancel()
		err := m.emit(ctx, p.message)
		rec := &registrationPushRecord{Kind: kind, Title: p.message.Title, EventAt: p.eventAt, SentAt: m.now()}
		if err != nil {
			rec.Error = err.Error()
			if m.metrics != nil {
				m.metrics.registrationPushFailures[p.kind].Add(1)
			}
			m.log.Warn("registration ntfy failed", "kind", kind, "err", err.Error())
		} else {
			if m.metrics != nil {
				m.metrics.registrationPushesSent[p.kind].Add(1)
			}
			m.log.Info("registration_push_sent", "kind", kind)
		}
		m.mu.Lock()
		m.lastPush = rec
		m.mu.Unlock()
	}()
}

// registrationStatusView is the GET /api/registration/status body.
type registrationStatusView struct {
	Topic             string                  `json:"topic"`
	Subscribed        bool                    `json:"subscribed"`
	Available         bool                    `json:"available"`
	ReceivedAt        *time.Time              `json:"received_at"`
	AgeSeconds        *float64                `json:"age_seconds"`
	Stale             bool                    `json:"stale"`
	StaleAfterSeconds float64                 `json:"stale_after_seconds"`
	State             string                  `json:"state"`
	Mode              *string                 `json:"mode"`
	PushEnabled       bool                    `json:"push_enabled"`
	PushEligible      bool                    `json:"push_eligible"`
	LastPush          *registrationPushRecord `json:"last_push"`
	Document          json.RawMessage         `json:"document"`
}

func (m *registrationMonitor) view(now time.Time) registrationStatusView {
	m.mu.Lock()
	defer m.mu.Unlock()
	v := registrationStatusView{
		Topic:             m.topic,
		Subscribed:        m.subscribed,
		Available:         m.doc != nil,
		StaleAfterSeconds: m.staleAfter.Seconds(),
		State:             registrationStateNames[registrationStateIndex(m.doc)],
		PushEnabled:       m.policy.pushEnabled,
		Document:          json.RawMessage("null"),
	}
	since := m.startedAt
	if m.doc != nil {
		at := m.receivedAt
		age := now.Sub(at).Seconds()
		v.ReceivedAt, v.AgeSeconds = &at, &age
		v.Mode = m.doc.Mode
		v.PushEligible = m.policy.pushEnabled && m.doc.mode() == registrationModeActive
		v.Document = m.raw
		since = at
	}
	v.Stale = now.Sub(since) > m.staleAfter
	if m.lastPush != nil {
		rec := *m.lastPush
		v.LastPush = &rec
	}
	return v
}

func (m *registrationMonitor) serveStatus(w http.ResponseWriter, _ *http.Request) {
	body, err := json.Marshal(m.view(m.now()))
	if err != nil {
		http.Error(w, "encode registration status", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	_, _ = w.Write(body)
}

func (m *registrationMonitor) register(mux *http.ServeMux) {
	mux.HandleFunc("GET /api/registration/status", m.serveStatus)
}

// writeRegistrationMetrics renders the registration series from atomics only.
func writeRegistrationMetrics(out *bytes.Buffer, metrics *notifierMetrics, scrapeAt time.Time) {
	var received, decodeErrors, dropped uint64
	var state, mode, lastNano, startNano, staleAfterNano, enabled int64
	var sent, failed [registrationKindCount]uint64
	var suppressed [registrationSuppressCount]uint64
	var zoneNudges [zoneNudgeOutcomeCount]uint64
	if metrics != nil {
		for i := range zoneNudges {
			zoneNudges[i] = metrics.registrationZoneNudges[i].Load()
		}
		received = metrics.registrationMessages.Load()
		decodeErrors = metrics.registrationDecodeErrors.Load()
		dropped = metrics.registrationDropped.Load()
		state = metrics.registrationState.Load()
		mode = metrics.registrationMode.Load()
		lastNano = metrics.registrationLastMessageNano.Load()
		startNano = metrics.registrationStartNano.Load()
		staleAfterNano = metrics.registrationStaleAfterNano.Load()
		enabled = metrics.registrationPushEnabled.Load()
		for i := range sent {
			sent[i] = metrics.registrationPushesSent[i].Load()
			failed[i] = metrics.registrationPushFailures[i].Load()
		}
		for i := range suppressed {
			suppressed[i] = metrics.registrationSuppressed[i].Load()
		}
	}
	header := func(name, help, typ string) {
		fmt.Fprintf(out, "# HELP %s %s\n# TYPE %s %s\n", name, help, name, typ)
	}
	header("sev_notifier_registration_messages_total", "Scene-registrar status messages received on the registration topic.", "counter")
	fmt.Fprintf(out, "sev_notifier_registration_messages_total %d\n", received)
	header("sev_notifier_registration_decode_errors_total", "Registration status messages rejected as malformed.", "counter")
	fmt.Fprintf(out, "sev_notifier_registration_decode_errors_total %d\n", decodeErrors)
	header("sev_notifier_registration_messages_dropped_total", "Registration status messages dropped because the monitor inbox was full.", "counter")
	fmt.Fprintf(out, "sev_notifier_registration_messages_dropped_total %d\n", dropped)
	header("sev_notifier_registration_pushes_total", "Registration pushes delivered to ntfy, by kind.", "counter")
	for i, name := range registrationKindNames {
		fmt.Fprintf(out, "sev_notifier_registration_pushes_total{kind=%q} %d\n", name, sent[i])
	}
	header("sev_notifier_registration_push_failures_total", "Registration pushes whose ntfy POST failed, by kind.", "counter")
	for i, name := range registrationKindNames {
		fmt.Fprintf(out, "sev_notifier_registration_push_failures_total{kind=%q} %d\n", name, failed[i])
	}
	header("sev_notifier_registration_pushes_suppressed_total", "Push-worthy registration transitions not pushed, by reason.", "counter")
	for i, name := range registrationSuppressNames {
		fmt.Fprintf(out, "sev_notifier_registration_pushes_suppressed_total{reason=%q} %d\n", name, suppressed[i])
	}
	header("sev_notifier_registration_zone_reload_nudges_total", "Zone-spec reloads triggered by a registration status naming a different spec, by reload outcome.", "counter")
	for i, name := range zoneNudgeOutcomeNames {
		fmt.Fprintf(out, "sev_notifier_registration_zone_reload_nudges_total{outcome=%q} %d\n", name, zoneNudges[i])
	}
	header("sev_notifier_registration_state", "Current scene-registrar state derived from the latest status (one-hot).", "gauge")
	for i, name := range registrationStateNames {
		fmt.Fprintf(out, "sev_notifier_registration_state{state=%q} %d\n", name, boolMetric(int64(i) == state))
	}
	header("sev_notifier_registration_mode_info", "Mode named by the latest registrar status; only active may push.", "gauge")
	for i, name := range registrationModeNames {
		fmt.Fprintf(out, "sev_notifier_registration_mode_info{mode=%q} %d\n", name, boolMetric(lastNano > 0 && int64(i) == mode))
	}
	header("sev_notifier_registration_push_enabled", "Whether REGISTRATION_PUSH_ENABLED allows registration pushes.", "gauge")
	fmt.Fprintf(out, "sev_notifier_registration_push_enabled %d\n", enabled)
	ref := lastNano
	if ref <= 0 {
		ref = startNano
	}
	age := ageSeconds(scrapeAt, ref)
	header("sev_notifier_registration_last_message_age_seconds", "Seconds since the last registration status was received; since startup when none has.", "gauge")
	fmt.Fprintf(out, "sev_notifier_registration_last_message_age_seconds %g\n", age)
	header("sev_notifier_registration_stale", "Whether no registration status has arrived within REGISTRATION_STALE_AFTER.", "gauge")
	stale := staleAfterNano > 0 && ref > 0 && age > time.Duration(staleAfterNano).Seconds()
	fmt.Fprintf(out, "sev_notifier_registration_stale %d\n", boolMetric(stale))
}
