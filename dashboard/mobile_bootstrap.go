package main

import (
	"net/http"
	"time"
)

// mobileClipMaxDurationSeconds is the clip bound advertised to clients in the
// bootstrap limits; it is the bound the clip route enforces.
const mobileClipMaxDurationSeconds = mobileEventClipMaxSeconds

type mobileBootstrap struct {
	Schema       string                      `json:"schema"`
	ServerTime   string                      `json:"server_time"`
	APIVersions  mobileBootstrapVersions     `json:"api_versions"`
	Capabilities mobileBootstrapCapabilities `json:"capabilities"`
	Limits       mobileBootstrapLimits       `json:"limits"`
}

type mobileBootstrapVersions struct {
	EventPage        string `json:"event_page"`
	EventDetail      string `json:"event_detail"`
	FeedbackRequest  string `json:"feedback_request"`
	FeedbackResource string `json:"feedback_resource"`
	FeedbackTaxonomy string `json:"feedback_taxonomy"`
}

type mobileBootstrapCapabilities struct {
	Events            mobileCapability `json:"events"`
	EventClip         mobileCapability `json:"event_clip"`
	Feedback          mobileCapability `json:"feedback"`
	InboxDispositions mobileCapability `json:"inbox_dispositions"`
	NativeLive        mobileCapability `json:"native_live"`
}

type mobileCapability struct {
	Enabled bool   `json:"enabled"`
	Status  string `json:"status"`
}

type mobileBootstrapLimits struct {
	EventPageMaxItems      int   `json:"event_page_max_items"`
	EventContextMaxSeconds int   `json:"event_context_max_seconds"`
	FeedbackMaxBytes       int64 `json:"feedback_max_bytes"`
	ClipMaxDurationSeconds int   `json:"clip_max_duration_seconds"`
	ClipMaxDownloadBytes   int64 `json:"clip_max_download_bytes"`
}

func (p *proxy) serveMobileBootstrap(w http.ResponseWriter, r *http.Request) {
	events := mobileCapability{Enabled: false, Status: "disabled"}
	if p.mobileEvents != nil && p.mobileEvents.enabled {
		events.Status = "unavailable"
		if p.mobileEvents.ready() {
			events.Enabled = true
			events.Status = "ready"
		}
	}
	feedback := mobileCapability{Enabled: false, Status: "disabled"}
	inboxDispositions := mobileCapability{Enabled: false, Status: "disabled"}
	if p.mobileFeedback != nil && p.mobileFeedback.enabled {
		feedback.Status = "unavailable"
		inboxDispositions.Status = "unavailable"
		if p.mobileFeedback.db != nil && p.mobileFeedback.startupErr == nil {
			feedback.Enabled = true
			feedback.Status = "ready"
			inboxDispositions.Enabled = true
			inboxDispositions.Status = "ready"
		}
	}
	// Native WebRTC with a TURN relay is not part of this build (see
	// native_live.go). The field stays in the response so the app reads
	// "disabled".
	nativeLive := mobileCapability{Enabled: false, Status: "disabled"}
	eventClip := mobileCapability{Enabled: false, Status: "disabled"}
	if p.mobileEvents != nil && p.mobileEvents.clipsEnabled {
		eventClip.Status = "unavailable"
		if p.mobileEvents.clipsReady() {
			eventClip.Enabled = true
			eventClip.Status = "ready"
		}
	}
	response := mobileBootstrap{
		Schema:     "swift-edge-vision.bootstrap/v1",
		ServerTime: mobileTimestamp(p.now().UTC()),
		APIVersions: mobileBootstrapVersions{
			EventPage:        "swift-edge-vision.event-page/v1",
			EventDetail:      "swift-edge-vision.event-detail/v1",
			FeedbackRequest:  mobileFeedbackSchema,
			FeedbackResource: "swift-edge-vision.feedback-resource/v1",
			FeedbackTaxonomy: mobileTaxonomyVersion,
		},
		Capabilities: mobileBootstrapCapabilities{
			Events:            events,
			EventClip:         eventClip,
			Feedback:          feedback,
			InboxDispositions: inboxDispositions,
			NativeLive:        nativeLive,
		},
		Limits: mobileBootstrapLimits{
			EventPageMaxItems:      100,
			EventContextMaxSeconds: int((2 * time.Minute) / time.Second),
			FeedbackMaxBytes:       mobileFeedbackMaxBody,
			ClipMaxDurationSeconds: mobileClipMaxDurationSeconds,
			ClipMaxDownloadBytes:   64 << 20,
		},
	}
	writeMobileJSON(w, http.StatusOK, response)
}
