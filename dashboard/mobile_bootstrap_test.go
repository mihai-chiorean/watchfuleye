package main

import (
	"encoding/json"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func TestMobileBootstrapIsConcreteAndHonest(t *testing.T) {
	now := time.Date(2026, 1, 4, 16, 5, 6, 0, time.UTC)
	feedback := newMobileFeedbackAPI(true, filepath.Join(t.TempDir(), "feedback.db"), func() time.Time { return now })
	t.Cleanup(feedback.close)
	if feedback.startupErr != nil {
		t.Fatal(feedback.startupErr)
	}
	p := &proxy{mobileFeedback: feedback, now: func() time.Time { return now }}
	recorder := httptest.NewRecorder()
	p.serveMobileBootstrap(recorder, httptest.NewRequest("GET", "/api/v1/bootstrap", nil))
	if recorder.Code != 200 {
		t.Fatalf("status = %d body=%s", recorder.Code, recorder.Body.String())
	}
	if got := recorder.Header().Get("Cache-Control"); got != "no-store" {
		t.Fatalf("Cache-Control = %q", got)
	}
	var response mobileBootstrap
	if err := json.Unmarshal(recorder.Body.Bytes(), &response); err != nil {
		t.Fatal(err)
	}
	if response.Schema != "swift-edge-vision.bootstrap/v1" || response.ServerTime != "2026-01-04T16:05:06.000Z" {
		t.Fatalf("identity = %#v", response)
	}
	if response.APIVersions.FeedbackTaxonomy != "1.0" || response.APIVersions.EventPage == "" {
		t.Fatalf("versions = %#v", response.APIVersions)
	}
	if response.Capabilities.Events.Enabled || response.Capabilities.Events.Status != "disabled" {
		t.Fatalf("unconfigured events must not be advertised: %#v", response.Capabilities.Events)
	}
	if !response.Capabilities.Feedback.Enabled || response.Capabilities.Feedback.Status != "ready" {
		t.Fatalf("feedback readiness = %#v", response.Capabilities.Feedback)
	}
	if response.Capabilities.EventClip.Enabled {
		t.Fatalf("event clips must remain disabled: %#v", response.Capabilities.EventClip)
	}
	if response.Limits.EventPageMaxItems != 100 || response.Limits.FeedbackMaxBytes != 16<<10 || response.Limits.ClipMaxDownloadBytes != 64<<20 {
		t.Fatalf("limits = %#v", response.Limits)
	}
	if body := recorder.Body.String(); containsAny(body, "127.0.0.1", "http://", "secret", "token") {
		t.Fatalf("bootstrap leaked internal topology or credential vocabulary: %s", body)
	}
}

func TestMobileBootstrapReportsAuthoritativeEventsWithoutOverclaimingClipBoundary(t *testing.T) {
	p := &proxy{
		mobileEvents: newMobileEventsAPI(
			true, "http://192.0.2.28:9093/api/events/mobile-source/v1", mobileEventsTestToken,
		),
		now: time.Now,
	}
	recorder := httptest.NewRecorder()
	p.serveMobileBootstrap(recorder, httptest.NewRequest("GET", "/api/v1/bootstrap", nil))
	var response mobileBootstrap
	if err := json.Unmarshal(recorder.Body.Bytes(), &response); err != nil {
		t.Fatal(err)
	}
	if response.Capabilities.Events.Status != "ready" || !response.Capabilities.Events.Enabled ||
		response.Capabilities.EventClip.Enabled || response.Capabilities.EventClip.Status != "disabled" {
		t.Fatalf("event capabilities = %#v", response.Capabilities)
	}
}

func TestMobileBootstrapReportsInboxDispositionReadinessAndNativeLiveDisabled(t *testing.T) {
	feedback := newMobileFeedbackAPI(true, filepath.Join(t.TempDir(), "feedback.db"), time.Now)
	t.Cleanup(feedback.close)
	p := &proxy{
		mobileFeedback: feedback,
		now:            time.Now,
	}
	recorder := httptest.NewRecorder()
	p.serveMobileBootstrap(recorder, httptest.NewRequest("GET", "/api/v1/bootstrap", nil))
	var response mobileBootstrap
	if err := json.Unmarshal(recorder.Body.Bytes(), &response); err != nil {
		t.Fatal(err)
	}
	if response.Capabilities.NativeLive.Enabled || response.Capabilities.NativeLive.Status != "disabled" ||
		!response.Capabilities.InboxDispositions.Enabled || response.Capabilities.InboxDispositions.Status != "ready" {
		t.Fatalf("extension capabilities = %#v", response.Capabilities)
	}
}

func TestMobileBootstrapReportsFeedbackDisabledOrUnavailable(t *testing.T) {
	tests := []struct {
		name     string
		feedback *mobileFeedbackAPI
		status   string
	}{
		{name: "disabled", feedback: newMobileFeedbackAPI(false, "", time.Now), status: "disabled"},
		{name: "unavailable", feedback: &mobileFeedbackAPI{enabled: true, startupErr: errMobileOperationReused}, status: "unavailable"},
	}
	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			p := &proxy{mobileFeedback: test.feedback, now: time.Now}
			recorder := httptest.NewRecorder()
			p.serveMobileBootstrap(recorder, httptest.NewRequest("GET", "/api/v1/bootstrap", nil))
			var response mobileBootstrap
			if err := json.Unmarshal(recorder.Body.Bytes(), &response); err != nil {
				t.Fatal(err)
			}
			if response.Capabilities.Feedback.Enabled || response.Capabilities.Feedback.Status != test.status {
				t.Fatalf("feedback capability = %#v", response.Capabilities.Feedback)
			}
		})
	}
}

func containsAny(value string, candidates ...string) bool {
	for _, candidate := range candidates {
		if len(candidate) > 0 && strings.Contains(value, candidate) {
			return true
		}
	}
	return false
}
