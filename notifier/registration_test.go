package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	ntfysink "github.com/mihai-chiorean/dwellfsm/sinks/ntfy"
)

// The fixtures in testdata/registration are written in the exact shape the
// Swift StatusDocument.encoded() produces (compact, sorted keys). No status
// JSON fixture exists on the Swift side yet; these are meant to be shared.

func registrationFixture(t *testing.T, name string) []byte {
	t.Helper()
	b, err := os.ReadFile(filepath.Join("testdata", "registration", name))
	if err != nil {
		t.Fatalf("read fixture %s: %v", name, err)
	}
	return b
}

// withMode rewrites the fixture's "mode" key: "" removes it.
func withMode(t *testing.T, payload []byte, mode string) []byte {
	t.Helper()
	var m map[string]any
	if err := json.Unmarshal(payload, &m); err != nil {
		t.Fatalf("fixture json: %v", err)
	}
	if mode == "" {
		delete(m, "mode")
	} else {
		m["mode"] = mode
	}
	out, err := json.Marshal(m)
	if err != nil {
		t.Fatalf("marshal: %v", err)
	}
	return out
}

// editFixture applies f to the decoded fixture and re-encodes it.
func editFixture(t *testing.T, payload []byte, f func(map[string]any)) []byte {
	t.Helper()
	var m map[string]any
	if err := json.Unmarshal(payload, &m); err != nil {
		t.Fatalf("fixture json: %v", err)
	}
	f(m)
	out, err := json.Marshal(m)
	if err != nil {
		t.Fatalf("marshal: %v", err)
	}
	return out
}

func mustTime(t *testing.T, s string) time.Time {
	t.Helper()
	v, err := time.Parse(time.RFC3339, s)
	if err != nil {
		t.Fatalf("parse %q: %v", s, err)
	}
	return v
}

type regClock struct {
	mu sync.Mutex
	t  time.Time
}

func (c *regClock) now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.t
}

func (c *regClock) set(t time.Time) {
	c.mu.Lock()
	c.t = t
	c.mu.Unlock()
}

type recordingEmitter struct {
	mu   sync.Mutex
	msgs []ntfysink.Message
	err  error
}

func (e *recordingEmitter) emit(_ context.Context, m ntfysink.Message) error {
	e.mu.Lock()
	defer e.mu.Unlock()
	e.msgs = append(e.msgs, m)
	return e.err
}

func (e *recordingEmitter) titles() []string {
	e.mu.Lock()
	defer e.mu.Unlock()
	out := make([]string, 0, len(e.msgs))
	for _, m := range e.msgs {
		out = append(out, m.Title)
	}
	return out
}

func (e *recordingEmitter) messages() []ntfysink.Message {
	e.mu.Lock()
	defer e.mu.Unlock()
	return append([]ntfysink.Message(nil), e.msgs...)
}

type registrationHarness struct {
	m       *registrationMonitor
	emitter *recordingEmitter
	clock   *regClock
	metrics *notifierMetrics
}

func newRegistrationHarness(t *testing.T, statePath string, enabled bool, start time.Time) *registrationHarness {
	t.Helper()
	h := &registrationHarness{emitter: &recordingEmitter{}, clock: &regClock{t: start}, metrics: &notifierMetrics{}}
	h.m = newRegistrationMonitor(discardLog(), "sev/camera/state/registration", registrationMonitorOptions{
		pushEnabled: enabled, subscribed: true, staleAfter: time.Hour, statePath: statePath,
		clickURL: "http://dash.example/",
	}, h.metrics, h.emitter.emit, h.clock.now)
	return h
}

// deliver hands one payload to the monitor at the given time and waits for
// any pushes it started.
func (h *registrationHarness) deliver(at time.Time, payload []byte) {
	h.clock.set(at)
	h.m.handle(payload)
	h.m.sends.Wait()
}

func (h *registrationHarness) sentKinds() map[string]uint64 {
	out := map[string]uint64{}
	for i, name := range registrationKindNames {
		if v := h.metrics.registrationPushesSent[i].Load(); v != 0 {
			out[name] = v
		}
	}
	return out
}

func (h *registrationHarness) suppressed() map[string]uint64 {
	out := map[string]uint64{}
	for i, name := range registrationSuppressNames {
		if v := h.metrics.registrationSuppressed[i].Load(); v != 0 {
			out[name] = v
		}
	}
	return out
}

func TestRegistrationFixturesDecode(t *testing.T) {
	entries, err := os.ReadDir(filepath.Join("testdata", "registration"))
	if err != nil {
		t.Fatal(err)
	}
	n := 0
	for _, e := range entries {
		if !strings.HasSuffix(e.Name(), ".json") {
			continue
		}
		n++
		t.Run(e.Name(), func(t *testing.T) {
			if _, err := decodeRegistrationDocument(registrationFixture(t, e.Name())); err != nil {
				t.Fatalf("decode: %v", err)
			}
		})
	}
	if n < 8 {
		t.Fatalf("found %d fixtures, want at least 8", n)
	}
}

func TestRegistrationDecodeTolerance(t *testing.T) {
	cases := []struct {
		name    string
		payload string
		wantErr bool
	}{
		{"empty object is fine", `{}`, false},
		{"only running", `{"running":true}`, false},
		{"null incident and result", `{"incident":null,"last_result":null,"mode":"active"}`, false},
		{"zulu and fractional timestamps", `{"incident":{"since":"2026-12-01T10:00:00.5Z"},"last_result":{"outcome":"failed","at":"2026-12-01T10:00:00Z"}}`, false},
		{"unknown fields everywhere", `{"x":1,"incident":{"since":"2026-12-01T10:00:00+00:00","y":[1]},"last_result":{"outcome":"fixed","at":"2026-12-01T10:00:00+00:00","detail":{"z":{}}}}`, false},
		{"empty payload", ``, true},
		{"whitespace", "  \n", true},
		{"json null", `null`, true},
		{"array", `[]`, true},
		{"not json", `not json`, true},
		{"truncated", `{"running":tr`, true},
		{"incident wrong type", `{"incident":"open"}`, true},
		{"incident without since", `{"incident":{"attempts":1}}`, true},
		{"result without at", `{"last_result":{"outcome":"fixed"}}`, true},
		{"result without outcome", `{"last_result":{"at":"2026-12-01T10:00:00+00:00"}}`, true},
		{"bad timestamp", `{"incident":{"since":"yesterday"}}`, true},
		{"numeric timestamp", `{"incident":{"since":1764583200}}`, true},
		{"mode wrong type", `{"mode":5}`, true},
		{"attempts fractional", `{"incident":{"since":"2026-12-01T10:00:00+00:00","attempts":1.5}}`, true},
		{"oversize", `{"pad":"` + strings.Repeat("x", registrationMaxPayloadBytes) + `"}`, true},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_, err := decodeRegistrationDocument([]byte(tc.payload))
			if (err != nil) != tc.wantErr {
				t.Fatalf("err = %v, wantErr %v", err, tc.wantErr)
			}
			if err != nil && !errors.Is(err, errRegistrationPayload) {
				t.Fatalf("error %v does not wrap errRegistrationPayload", err)
			}
		})
	}
}

func TestRegistrationMalformedIsCountedAndKeepsLatest(t *testing.T) {
	start := mustTime(t, "2026-11-29T09:16:05Z")
	h := newRegistrationHarness(t, "", true, start)
	h.deliver(start, registrationFixture(t, "shadow_dry_run.json"))
	for _, bad := range []string{`garbage`, `{"incident":42}`, ``} {
		h.deliver(start, []byte(bad))
	}
	if got := h.metrics.registrationDecodeErrors.Load(); got != 3 {
		t.Fatalf("decode errors = %d, want 3", got)
	}
	if got := h.metrics.registrationMessages.Load(); got != 4 {
		t.Fatalf("messages = %d, want 4", got)
	}
	v := h.m.view(start)
	if !v.Available || v.Mode == nil || *v.Mode != "shadow" {
		t.Fatalf("latest good document was not kept: %+v", v)
	}
}

// Mode absent / shadow / anything-but-active x switch off / on.
func TestRegistrationPushRequiresActiveModeAndSwitch(t *testing.T) {
	base := registrationFixture(t, "active_failure.json")
	now := mustTime(t, "2026-11-29T09:16:05Z")
	cases := []struct {
		mode       string
		enabled    bool
		wantPush   bool
		wantReason string
	}{
		{"", false, false, "mode_not_active"},
		{"", true, false, "mode_not_active"},
		{"shadow", false, false, "mode_not_active"},
		{"shadow", true, false, "mode_not_active"},
		{"publish", true, false, "mode_not_active"}, // what Swift's RegistrarMode emits today
		{"ACTIVE", true, false, "mode_not_active"},
		{"active ", true, false, "mode_not_active"},
		{"active", false, false, "disabled"},
		{"active", true, true, ""},
	}
	for _, tc := range cases {
		name := "mode=" + tc.mode
		if tc.mode == "" {
			name = "mode=absent"
		}
		if tc.enabled {
			name += "/switch=on"
		} else {
			name += "/switch=off"
		}
		t.Run(name, func(t *testing.T) {
			h := newRegistrationHarness(t, "", tc.enabled, now)
			h.deliver(now, withMode(t, base, tc.mode))
			got := len(h.emitter.titles())
			if tc.wantPush != (got == 1) || got > 1 {
				t.Fatalf("pushes = %d (%v), wantPush %v", got, h.emitter.titles(), tc.wantPush)
			}
			if tc.wantReason != "" && h.suppressed()[tc.wantReason] != 1 {
				t.Fatalf("suppressed = %v, want %s", h.suppressed(), tc.wantReason)
			}
			// The marker is consumed either way: a re-delivery never pushes.
			h.deliver(now.Add(time.Minute), withMode(t, base, tc.mode))
			if len(h.emitter.titles()) != got {
				t.Fatalf("re-delivery pushed again: %v", h.emitter.titles())
			}
		})
	}
}

func TestRegistrationSwitchOnLaterDoesNotReplayConsumedIncident(t *testing.T) {
	path := filepath.Join(t.TempDir(), "registration-push-v1.json")
	now := mustTime(t, "2026-11-29T09:16:05Z")
	off := newRegistrationHarness(t, path, false, now)
	off.deliver(now, registrationFixture(t, "active_failure.json"))
	on := newRegistrationHarness(t, path, true, now.Add(time.Minute))
	on.deliver(now.Add(time.Minute), registrationFixture(t, "active_failure.json"))
	if titles := append(off.emitter.titles(), on.emitter.titles()...); len(titles) != 0 {
		t.Fatalf("pushed %v", titles)
	}
}

// The whole incident lifecycle, one document after another, with the exact
// push texts.
func TestRegistrationTransitionsAndTexts(t *testing.T) {
	h := newRegistrationHarness(t, filepath.Join(t.TempDir(), "state.json"), true, time.Time{})
	steps := []struct {
		fixture   string
		at        string
		wantTitle string
		wantBody  string
		wantPrio  string
		wantTags  string
		wantKind  string
		wantState string
	}{
		{
			fixture: "shadow_dry_run.json", at: "2026-11-29T08:16:02Z", wantState: "incident",
		},
		{
			fixture: "active_failure.json", at: "2026-11-29T09:16:02Z",
			wantTitle: "Camera moved — not fixed",
			wantBody:  "Alerts stay paused. Repair failed: bike 6 px outside the moved zone. Paused for 1 h after 3 automatic attempts; still retrying.",
			wantPrio:  "high", wantTags: "warning,camera", wantKind: "failure", wantState: "needs_attention",
		},
		{
			fixture: "active_reminder.json", at: "2026-11-30T09:16:02Z",
			wantTitle: "Camera moved — not fixed",
			wantBody:  "Alerts stay paused. Repair failed: fit gate: 41 inliers < 60. Paused for 25 h after 5 automatic attempts; still retrying.",
			wantPrio:  "high", wantTags: "warning,camera", wantKind: "reminder", wantState: "needs_attention",
		},
		{
			fixture: "active_fixed_open.json", at: "2026-11-30T15:16:31Z",
			wantTitle: "Camera moved — fixed",
			wantBody:  "camera moved 118 px. Zones re-registered (revision 50); alerts are back on. bike inside the moved zone (3 of 3 boxes)",
			wantPrio:  "default", wantTags: "white_check_mark,camera", wantKind: "fixed", wantState: "repaired",
		},
		{
			// The incident closes; last_result is unchanged, so nothing new.
			fixture: "active_fixed_closed.json", at: "2026-11-30T15:17:00Z", wantState: "ok",
		},
		{
			fixture: "active_refreshed_manual.json", at: "2026-12-01T10:00:01Z",
			wantTitle: "Camera landmarks refreshed",
			wantBody:  "The camera did not move; landmark images were refreshed for the current light (revision 51). Alerts are back on.",
			wantPrio:  "default", wantTags: "white_check_mark,camera", wantKind: "refreshed", wantState: "ok",
		},
		{
			fixture: "active_not_needed.json", at: "2026-12-01T13:31:01Z",
			wantTitle: "Camera landmarks — not fixed",
			wantBody:  "Alerts stay paused. The registrar found nothing to repair: the camera did not move. The detector still reports the scene as not valid. Paused for 2 h after 3 automatic attempts; still retrying.",
			wantPrio:  "high", wantTags: "warning,camera", wantKind: "failure", wantState: "needs_attention",
		},
	}
	sent := 0
	for _, s := range steps {
		before := len(h.emitter.messages())
		h.deliver(mustTime(t, s.at), registrationFixture(t, s.fixture))
		msgs := h.emitter.messages()
		if s.wantTitle == "" {
			if len(msgs) != before {
				t.Fatalf("%s: unexpected push %+v", s.fixture, msgs[before:])
			}
		} else {
			if len(msgs) != before+1 {
				t.Fatalf("%s: pushes %d -> %d, want one", s.fixture, before, len(msgs))
			}
			m := msgs[before]
			if m.Title != s.wantTitle || m.Body != s.wantBody || m.Priority != s.wantPrio || m.Tags != s.wantTags {
				t.Fatalf("%s: got %+v\nwant title=%q body=%q prio=%q tags=%q", s.fixture, m, s.wantTitle, s.wantBody, s.wantPrio, s.wantTags)
			}
			if m.Click != "http://dash.example/" {
				t.Fatalf("%s: click = %q", s.fixture, m.Click)
			}
			sent++
			v := h.m.view(mustTime(t, s.at))
			if v.LastPush == nil || v.LastPush.Kind != s.wantKind {
				t.Fatalf("%s: last push %+v, want kind %s", s.fixture, v.LastPush, s.wantKind)
			}
		}
		if got := h.m.view(mustTime(t, s.at)).State; got != s.wantState {
			t.Fatalf("%s: state = %s, want %s", s.fixture, got, s.wantState)
		}
	}
	want := map[string]uint64{"failure": 2, "reminder": 1, "fixed": 1, "refreshed": 1}
	got := h.sentKinds()
	for k, v := range want {
		if got[k] != v {
			t.Fatalf("pushes by kind = %v, want %v", got, want)
		}
	}
	if sent != 5 {
		t.Fatalf("sent = %d", sent)
	}
}

func TestRegistrationRetainedRedeliveryAfterRestart(t *testing.T) {
	path := filepath.Join(t.TempDir(), "nested", "registration-push-v1.json")
	sequence := []struct{ fixture, at string }{
		{"active_failure.json", "2026-11-29T09:16:02Z"},
		{"active_reminder.json", "2026-11-30T09:16:02Z"},
		{"active_fixed_open.json", "2026-11-30T15:16:31Z"},
		{"active_refreshed_manual.json", "2026-12-01T10:00:01Z"},
	}
	first := newRegistrationHarness(t, path, true, time.Time{})
	for _, s := range sequence {
		first.deliver(mustTime(t, s.at), registrationFixture(t, s.fixture))
		// A broker reconnect re-delivers the retained document to the same process.
		first.deliver(mustTime(t, s.at).Add(time.Second), registrationFixture(t, s.fixture))
	}
	if got := first.emitter.titles(); len(got) != len(sequence) {
		t.Fatalf("first process pushed %v, want %d", got, len(sequence))
	}
	// Every document re-delivered to a restarted notifier pushes nothing.
	for _, s := range sequence {
		t.Run(s.fixture, func(t *testing.T) {
			restarted := newRegistrationHarness(t, path, true, time.Time{})
			restarted.deliver(mustTime(t, s.at).Add(time.Minute), registrationFixture(t, s.fixture))
			if got := restarted.emitter.titles(); len(got) != 0 {
				t.Fatalf("restart re-pushed %v", got)
			}
		})
	}
}

func TestRegistrationOutOfOrderDocuments(t *testing.T) {
	cases := []struct {
		name       string
		first      string
		second     string
		wantPushes int
		wantReason string
	}{
		{"older failure after reminder", "active_reminder.json", "active_failure.json", 1, "out_of_order"},
		{"older fixed after refreshed", "active_refreshed_manual.json", "active_fixed_closed.json", 1, "out_of_order"},
		{"older shadow document after failure", "active_failure.json", "shadow_dry_run.json", 1, ""},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			h := newRegistrationHarness(t, "", true, time.Time{})
			h.m.policy.maxEventAge = 0
			now := mustTime(t, "2026-12-01T10:00:01Z")
			h.deliver(now, registrationFixture(t, tc.first))
			h.deliver(now, registrationFixture(t, tc.second))
			if got := len(h.emitter.titles()); got != tc.wantPushes {
				t.Fatalf("pushes = %v, want %d", h.emitter.titles(), tc.wantPushes)
			}
			if tc.wantReason != "" && h.suppressed()[tc.wantReason] != 1 {
				t.Fatalf("suppressed = %v, want %s", h.suppressed(), tc.wantReason)
			}
		})
	}
}

func TestRegistrationPolicyEdges(t *testing.T) {
	failure := registrationFixture(t, "active_failure.json")
	fixedOpen := registrationFixture(t, "active_fixed_open.json")
	cases := []struct {
		name       string
		at         string
		docs       [][]byte
		wantTitles []string
		wantReason string
	}{
		{
			name: "too old on first sight", at: "2026-11-29T12:00:00Z",
			docs: [][]byte{failure}, wantReason: "too_old",
		},
		{
			name: "refresh-trigger success never pushes", at: "2026-11-30T15:16:31Z",
			docs: [][]byte{editFixture(t, fixedOpen, func(m map[string]any) {
				m["last_result"].(map[string]any)["trigger"] = "refresh"
			})},
		},
		{
			name: "dry_run result never pushes", at: "2026-11-29T08:16:01Z",
			docs: [][]byte{withMode(t, registrationFixture(t, "shadow_dry_run.json"), "active")},
		},
		{
			name: "second auto fix in same incident without a failure push between is a repeat", at: "2026-11-30T16:00:01Z",
			docs: [][]byte{fixedOpen, editFixture(t, fixedOpen, func(m map[string]any) {
				m["last_result"].(map[string]any)["at"] = "2026-11-30T16:00:00+00:00"
			})},
			wantTitles: []string{"Camera moved — fixed"}, wantReason: "repeat",
		},
		{
			name: "auto fix after an intervening failure push is not a repeat", at: "2026-11-30T16:00:01Z",
			docs: [][]byte{fixedOpen, editFixture(t, fixedOpen, func(m map[string]any) {
				m["last_result"].(map[string]any)["at"] = "2026-11-30T16:00:00+00:00"
				m["incident"].(map[string]any)["last_failure_push"] = "2026-11-30T15:40:00+00:00"
			})},
			wantTitles: []string{"Camera moved — fixed", "Camera moved — fixed"}, wantReason: "superseded",
		},
		{
			name: "manual failure push carries no automatic note", at: "2026-11-29T09:16:01Z",
			docs: [][]byte{editFixture(t, failure, func(m map[string]any) {
				m["last_result"].(map[string]any)["trigger"] = "manual"
			})},
			wantTitles: []string{"Camera moved — not fixed"},
		},
		{
			name: "failure marker without a result of this incident", at: "2026-11-29T09:16:01Z",
			docs: [][]byte{editFixture(t, failure, func(m map[string]any) {
				m["last_result"] = nil
			})},
			wantTitles: []string{"Camera moved — not fixed"},
		},
		{
			name: "revision unknown prints None", at: "2026-11-30T15:16:31Z",
			docs: [][]byte{editFixture(t, fixedOpen, func(m map[string]any) {
				m["last_result"].(map[string]any)["revision"] = nil
			})},
			wantTitles: []string{"Camera moved — fixed"},
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			h := newRegistrationHarness(t, "", true, time.Time{})
			for _, d := range tc.docs {
				h.deliver(mustTime(t, tc.at), d)
			}
			got := h.emitter.titles()
			if strings.Join(got, "|") != strings.Join(tc.wantTitles, "|") {
				t.Fatalf("titles = %q, want %q", got, tc.wantTitles)
			}
			if tc.wantReason != "" && h.suppressed()[tc.wantReason] == 0 {
				t.Fatalf("suppressed = %v, want %s", h.suppressed(), tc.wantReason)
			}
		})
	}
}

func TestRegistrationPushBodies(t *testing.T) {
	h := newRegistrationHarness(t, "", true, time.Time{})
	manual := editFixture(t, registrationFixture(t, "active_failure.json"), func(m map[string]any) {
		m["last_result"].(map[string]any)["trigger"] = "manual"
	})
	h.deliver(mustTime(t, "2026-11-29T09:16:01Z"), manual)
	if body := h.emitter.messages()[0].Body; body != "Alerts stay paused. Repair failed: bike 6 px outside the moved zone." {
		t.Fatalf("manual body = %q", body)
	}

	h2 := newRegistrationHarness(t, "", true, time.Time{})
	noResult := editFixture(t, registrationFixture(t, "active_failure.json"), func(m map[string]any) { m["last_result"] = nil })
	h2.deliver(mustTime(t, "2026-11-29T09:16:01Z"), noResult)
	if body := h2.emitter.messages()[0].Body; !strings.HasPrefix(body, "Alerts stay paused. The camera's zones could not be re-registered.") {
		t.Fatalf("no-result body = %q", body)
	}

	h3 := newRegistrationHarness(t, "", true, time.Time{})
	noRev := editFixture(t, registrationFixture(t, "active_fixed_open.json"), func(m map[string]any) {
		m["last_result"].(map[string]any)["revision"] = nil
	})
	h3.deliver(mustTime(t, "2026-11-30T15:16:31Z"), noRev)
	if body := h3.emitter.messages()[0].Body; !strings.Contains(body, "(revision None)") {
		t.Fatalf("no-revision body = %q", body)
	}
}

func TestRegistrationUnknownFieldsPassThrough(t *testing.T) {
	now := mustTime(t, "2026-11-29T09:16:02Z")
	h := newRegistrationHarness(t, "", true, now)
	h.deliver(now, registrationFixture(t, "active_failure_unknown_fields.json"))
	if got := h.emitter.titles(); len(got) != 1 || got[0] != "Camera moved — not fixed" {
		t.Fatalf("titles = %v", got)
	}
	rec := httptest.NewRecorder()
	h.m.serveStatus(rec, httptest.NewRequest(http.MethodGet, "/api/registration/status", nil))
	if !strings.Contains(rec.Body.String(), `"registrar_version":"0.1.0"`) {
		t.Fatalf("unknown field not passed through: %s", rec.Body.String())
	}
}

func TestRegistrationSlowOrFailingNtfyDoesNotBlock(t *testing.T) {
	now := mustTime(t, "2026-11-29T09:16:02Z")
	release := make(chan struct{})
	metrics := &notifierMetrics{}
	m := newRegistrationMonitor(discardLog(), "t", registrationMonitorOptions{pushEnabled: true}, metrics,
		func(ctx context.Context, _ ntfysink.Message) error {
			select {
			case <-release:
			case <-ctx.Done():
			}
			return errors.New("ntfy down")
		}, func() time.Time { return now })
	done := make(chan struct{})
	go func() {
		m.handle(registrationFixture(t, "active_failure.json"))
		m.handle(registrationFixture(t, "active_fixed_open.json"))
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("handle blocked on a slow ntfy POST")
	}
	close(release)
	m.sends.Wait()
	if got := metrics.registrationPushFailures[registrationKindFailure].Load(); got != 1 {
		t.Fatalf("failure-kind push failures = %d, want 1", got)
	}
	v := m.view(now)
	if v.LastPush == nil || v.LastPush.Error == "" {
		t.Fatalf("last push should record the error: %+v", v.LastPush)
	}
}

func TestRegistrationInboxIsBoundedAndRunDrains(t *testing.T) {
	now := mustTime(t, "2026-11-29T09:16:02Z")
	h := newRegistrationHarness(t, "", false, now)
	for range registrationInboxCapacity + 3 {
		h.m.offer(registrationFixture(t, "shadow_dry_run.json"))
	}
	if got := h.metrics.registrationDropped.Load(); got != 3 {
		t.Fatalf("dropped = %d, want 3", got)
	}
	ctx, cancel := context.WithCancel(context.Background())
	stopped := make(chan struct{})
	go func() { h.m.run(ctx); close(stopped) }()
	waitForCondition(t, "inbox drained", func() bool {
		return h.metrics.registrationMessages.Load() == registrationInboxCapacity
	})
	cancel()
	<-stopped
}

func TestRegistrationPushStatePersistence(t *testing.T) {
	dir := t.TempDir()
	cases := []struct {
		name    string
		content string
		wantErr bool
	}{
		{"missing", "", false},
		{"corrupt", "{nope", true},
		{"wrong schema", `{"schema":"other/v9"}`, true},
		{"oversize", strings.Repeat(" ", registrationMaxPayloadBytes+2), true},
		{"valid", `{"schema":"` + registrationStateSchema + `","last_failure_push":"2026-11-29T09:16:00Z"}`, false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			path := filepath.Join(dir, strings.ReplaceAll(tc.name, " ", "_")+".json")
			if tc.content != "" {
				if err := os.WriteFile(path, []byte(tc.content), 0o600); err != nil {
					t.Fatal(err)
				}
			}
			st, err := loadRegistrationPushState(path)
			if (err != nil) != tc.wantErr {
				t.Fatalf("err = %v, wantErr %v", err, tc.wantErr)
			}
			if st.Schema != registrationStateSchema {
				t.Fatalf("schema = %q", st.Schema)
			}
			// A monitor over a bad file still starts, empty.
			newRegistrationMonitor(discardLog(), "t", registrationMonitorOptions{statePath: path}, nil, nil, nil)
		})
	}
	if _, err := loadRegistrationPushState(dir); err == nil {
		t.Fatal("reading a directory should fail")
	}

	path := filepath.Join(dir, "roundtrip.json")
	want := registrationPushState{LastFailurePush: mustTime(t, "2026-11-29T09:16:00Z"), LastSuccessAt: mustTime(t, "2026-11-30T15:16:30Z")}
	if err := saveRegistrationPushState(path, want); err != nil {
		t.Fatal(err)
	}
	got, err := loadRegistrationPushState(path)
	if err != nil || !got.LastFailurePush.Equal(want.LastFailurePush) || !got.LastSuccessAt.Equal(want.LastSuccessAt) {
		t.Fatalf("round trip = %+v, %v", got, err)
	}
	if err := saveRegistrationPushState("relative/path.json", want); err == nil {
		t.Fatal("relative path should be rejected by the atomic writer")
	}
	// A save failure is logged, never fatal, and the in-memory dedupe holds.
	h := newRegistrationHarness(t, "relative/path.json", true, mustTime(t, "2026-11-29T09:16:02Z"))
	h.deliver(mustTime(t, "2026-11-29T09:16:02Z"), registrationFixture(t, "active_failure.json"))
	h.deliver(mustTime(t, "2026-11-29T09:16:03Z"), registrationFixture(t, "active_failure.json"))
	if len(h.emitter.titles()) != 1 {
		t.Fatalf("titles = %v", h.emitter.titles())
	}
}

func TestRegistrationStatusAPIAndStaleness(t *testing.T) {
	start := mustTime(t, "2026-11-29T09:00:00Z")
	h := newRegistrationHarness(t, "", false, start)
	mux := http.NewServeMux()
	h.m.register(mux)
	get := func() registrationStatusView {
		t.Helper()
		rec := httptest.NewRecorder()
		mux.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/api/registration/status", nil))
		if rec.Code != http.StatusOK || rec.Header().Get("Content-Type") != "application/json" {
			t.Fatalf("status %d content-type %q", rec.Code, rec.Header().Get("Content-Type"))
		}
		var v registrationStatusView
		if err := json.Unmarshal(rec.Body.Bytes(), &v); err != nil {
			t.Fatalf("decode: %v (%s)", err, rec.Body.String())
		}
		return v
	}
	steps := []struct {
		name       string
		at         time.Time
		deliver    []byte
		wantAvail  bool
		wantStale  bool
		wantState  string
		wantMode   string
		wantPushOK bool
	}{
		{"nothing yet, fresh", start.Add(30 * time.Minute), nil, false, false, "unknown", "", false},
		{"nothing for longer than stale_after", start.Add(61 * time.Minute), nil, false, true, "unknown", "", false},
		{"shadow status arrives", start.Add(62 * time.Minute), registrationFixture(t, "shadow_dry_run.json"), true, false, "incident", "shadow", false},
		{"then goes quiet", start.Add(123 * time.Minute), nil, true, true, "incident", "shadow", false},
		{"active status, switch off", start.Add(124 * time.Minute), registrationFixture(t, "active_failure.json"), true, false, "needs_attention", "active", false},
	}
	for _, s := range steps {
		h.clock.set(s.at)
		if s.deliver != nil {
			h.deliver(s.at, s.deliver)
		}
		v := get()
		if v.Available != s.wantAvail || v.Stale != s.wantStale || v.State != s.wantState || v.PushEligible != s.wantPushOK {
			t.Fatalf("%s: %+v", s.name, v)
		}
		if s.wantMode != "" && (v.Mode == nil || *v.Mode != s.wantMode) {
			t.Fatalf("%s: mode %v", s.name, v.Mode)
		}
		if v.Topic != "sev/camera/state/registration" || !v.Subscribed || v.StaleAfterSeconds != 3600 {
			t.Fatalf("%s: static fields %+v", s.name, v)
		}
		var buf bytes.Buffer
		writeRegistrationMetrics(&buf, h.metrics, s.at)
		wantStale := "sev_notifier_registration_stale 0\n"
		if s.wantStale {
			wantStale = "sev_notifier_registration_stale 1\n"
		}
		if !strings.Contains(buf.String(), wantStale) {
			t.Fatalf("%s: metrics missing %q:\n%s", s.name, wantStale, buf.String())
		}
		if !strings.Contains(buf.String(), `sev_notifier_registration_state{state="`+s.wantState+`"} 1`) {
			t.Fatalf("%s: state gauge wrong:\n%s", s.name, buf.String())
		}
	}
}

func TestRegistrationMetricsExposition(t *testing.T) {
	now := mustTime(t, "2026-11-29T09:16:02Z")
	h := newRegistrationHarness(t, "", true, now)
	h.deliver(now, registrationFixture(t, "active_failure.json"))
	h.deliver(now, []byte("junk"))
	h.deliver(now.Add(90*time.Second), registrationFixture(t, "active_failure.json"))

	rec := httptest.NewRecorder()
	metricsHandler(h.metrics, nil, nil, func() time.Time { return now.Add(100 * time.Second) })(rec, httptest.NewRequest(http.MethodGet, "/metrics", nil))
	body := rec.Body.String()
	for _, want := range []string{
		"sev_notifier_registration_messages_total 3\n",
		"sev_notifier_registration_decode_errors_total 1\n",
		"sev_notifier_registration_messages_dropped_total 0\n",
		`sev_notifier_registration_pushes_total{kind="failure"} 1`,
		`sev_notifier_registration_pushes_total{kind="fixed"} 0`,
		`sev_notifier_registration_push_failures_total{kind="failure"} 0`,
		`sev_notifier_registration_pushes_suppressed_total{reason="disabled"} 0`,
		`sev_notifier_registration_state{state="needs_attention"} 1`,
		`sev_notifier_registration_state{state="ok"} 0`,
		`sev_notifier_registration_mode_info{mode="active"} 1`,
		`sev_notifier_registration_mode_info{mode="shadow"} 0`,
		"sev_notifier_registration_push_enabled 1\n",
		"sev_notifier_registration_last_message_age_seconds 10\n",
		"sev_notifier_registration_stale 0\n",
		"# TYPE sev_notifier_registration_pushes_total counter\n",
	} {
		if !strings.Contains(body, want) {
			t.Fatalf("metrics missing %q", want)
		}
	}

	// Nil metrics render zeros without panicking.
	var buf bytes.Buffer
	writeRegistrationMetrics(&buf, nil, now)
	if !strings.Contains(buf.String(), `sev_notifier_registration_state{state="unknown"} 1`) {
		t.Fatalf("nil metrics:\n%s", buf.String())
	}
}

func TestRegistrationModeAndStateIndexes(t *testing.T) {
	mode := func(s string) *registrationDocument { return &registrationDocument{Mode: &s} }
	cases := []struct {
		doc       *registrationDocument
		wantMode  string
		wantState string
	}{
		{nil, "absent", "unknown"},
		{&registrationDocument{}, "absent", "ok"},
		{mode("active"), "active", "ok"},
		{mode("shadow"), "shadow", "ok"},
		{mode("publish"), "other", "ok"},
		{&registrationDocument{Incident: &registrationIncident{LastPushKind: "refreshed"}}, "absent", "repaired"},
	}
	for _, tc := range cases {
		if got := registrationModeNames[registrationModeIndex(tc.doc)]; got != tc.wantMode {
			t.Fatalf("mode %+v = %s, want %s", tc.doc, got, tc.wantMode)
		}
		if got := registrationStateNames[registrationStateIndex(tc.doc)]; got != tc.wantState {
			t.Fatalf("state %+v = %s, want %s", tc.doc, got, tc.wantState)
		}
	}
}

func TestEnvBoolAndRegistrationConfig(t *testing.T) {
	cases := []struct {
		value string
		want  bool
	}{
		{"", false}, {"0", false}, {"false", false}, {"yes", false}, {"1", true}, {"true", true}, {"TRUE", true}, {" 1 ", true},
	}
	for _, tc := range cases {
		t.Run("value="+tc.value, func(t *testing.T) {
			t.Setenv("REGISTRATION_PUSH_ENABLED", tc.value)
			if got := loadConfig().RegistrationPushEnabled; got != tc.want {
				t.Fatalf("got %v, want %v", got, tc.want)
			}
		})
	}
	t.Setenv("REGISTRATION_STALE_AFTER", "15m")
	t.Setenv("REGISTRATION_PUSH_STATE_PATH", "/tmp/x.json")
	t.Setenv("MQTT_TOPIC_PREFIX", "sev/garage")
	cfg := loadConfig()
	if cfg.RegistrationStaleAfter != 15*time.Minute || cfg.RegistrationStatePath != "/tmp/x.json" || cfg.mqttRegistrationTopic() != "sev/garage/state/registration" {
		t.Fatalf("cfg = %v %v %v", cfg.RegistrationStaleAfter, cfg.RegistrationStatePath, cfg.mqttRegistrationTopic())
	}
	t.Setenv("REGISTRATION_STALE_AFTER", "")
	t.Setenv("REGISTRATION_PUSH_STATE_PATH", "")
	cfg = loadConfig()
	if cfg.RegistrationStaleAfter != defaultRegistrationStaleAfter || cfg.RegistrationStatePath != defaultRegistrationStatePath {
		t.Fatalf("defaults = %v %v", cfg.RegistrationStaleAfter, cfg.RegistrationStatePath)
	}
}

// The registration topic rides the existing MQTT session: subscribed at QoS 1
// only when a monitor is wired, routed straight to the monitor, and never
// counted or processed as a detections frame.
func TestConsumeMQTTOnce_RoutesRegistrationTopic(t *testing.T) {
	p, _, stopHub := newTransportTestPipeline(t, true)
	t.Cleanup(stopHub)
	now := mustTime(t, "2026-11-29T09:16:02Z")
	h := newRegistrationHarness(t, "", false, now)
	p.registration = h.m
	mq := newFakeMQTTHarness()
	clock := &frameClock{metrics: p.metrics}

	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- p.consumeMQTTOnce(ctx, clock, mq.dial) }()
	waitForCondition(t, "three subscriptions", func() bool { return len(mq.client.subscriptions()) == 3 })
	var found bool
	for _, s := range mq.client.subscriptions() {
		if s.topic == "sev/camera/state/registration" {
			found = true
			if s.qos != 1 {
				t.Fatalf("registration qos = %d, want 1", s.qos)
			}
		}
	}
	if !found {
		t.Fatalf("registration topic not subscribed: %+v", mq.client.subscriptions())
	}

	mq.deliver("sev/camera/state/registration", registrationFixture(t, "shadow_dry_run.json"))
	select {
	case payload := <-h.m.inbox:
		h.m.handle(payload)
	case <-time.After(5 * time.Second):
		t.Fatal("registration payload did not reach the monitor inbox")
	}
	if !h.m.view(now).Available {
		t.Fatal("monitor did not record the status")
	}
	if got := p.metrics.mqttMessages.Load(); got != 0 {
		t.Fatalf("registration payload counted as a detections message: %d", got)
	}
	cancel()
	if err := <-done; err != nil {
		t.Fatalf("consumeMQTTOnce: %v", err)
	}
}

func TestRegistrationNtfyEmitterPostsMessage(t *testing.T) {
	type posted struct{ path, title, prio, tags, click, body string }
	ch := make(chan posted, 1)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b := new(bytes.Buffer)
		_, _ = b.ReadFrom(r.Body)
		ch <- posted{r.URL.Path, r.Header.Get("Title"), r.Header.Get("Priority"), r.Header.Get("Tags"), r.Header.Get("Click"), b.String()}
		_, _ = w.Write([]byte(`{"id":"x"}`))
	}))
	t.Cleanup(srv.Close)
	emit := newRegistrationNtfyEmitter(config{NtfyBaseURL: srv.URL + "/", NtfyTopic: "test-topic"})
	msg := ntfysink.Message{Title: "Camera moved — fixed", Body: "b", Priority: "default", Tags: "white_check_mark,camera", Click: "http://dash.example/"}
	if err := emit(context.Background(), msg); err != nil {
		t.Fatalf("emit: %v", err)
	}
	got := <-ch
	if got.path != "/test-topic" || got.title != msg.Title || got.prio != "default" || got.tags != msg.Tags || got.click != msg.Click || got.body != "b" {
		t.Fatalf("posted %+v", got)
	}
}
