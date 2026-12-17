package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"
)

func TestMobileFeedbackDisabledFailsHonestly(t *testing.T) {
	api := newMobileFeedbackAPI(false, filepath.Join(t.TempDir(), "feedback.db"), time.Now)
	recorder := putMobileFeedback(t, api, "op-1", validMobileFeedbackBody("feedback-1", "op-1", "bike-1"))
	if recorder.Code != http.StatusServiceUnavailable {
		t.Fatalf("status = %d, want %d", recorder.Code, http.StatusServiceUnavailable)
	}
	assertMobileErrorCode(t, recorder.Body.Bytes(), "feedback_unavailable")
}

func TestMobileFeedbackCommitRetryRevisionAndRestart(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "feedback.db")
	now := time.Date(2026, 1, 4, 15, 0, 0, 0, time.UTC)
	api := newMobileFeedbackAPI(true, dbPath, func() time.Time { return now })
	t.Cleanup(api.close)
	if api.startupErr != nil {
		t.Fatal(api.startupErr)
	}

	firstBody := validMobileFeedbackBody("feedback-1", "op-1", "bike-1")
	first := putMobileFeedback(t, api, "op-1", firstBody)
	if first.Code != http.StatusOK {
		t.Fatalf("first status = %d body=%s", first.Code, first.Body.String())
	}
	firstResource := decodeFeedbackResource(t, first.Body.Bytes())
	if firstResource.Revision != 1 || firstResource.LastOperationID != "op-1" {
		t.Fatalf("first resource = %#v", firstResource)
	}
	wantDigest := sha256.Sum256(firstBody)
	if firstResource.LastOperationPayloadSHA256 != hex.EncodeToString(wantDigest[:]) {
		t.Fatalf("payload digest = %q", firstResource.LastOperationPayloadSHA256)
	}
	if got := first.Header().Get("ETag"); got != `"`+firstResource.ETag+`"` {
		t.Fatalf("ETag header = %q, body = %q", got, firstResource.ETag)
	}

	now = now.Add(time.Minute)
	retry := putMobileFeedback(t, api, "op-1", firstBody)
	if retry.Code != http.StatusOK || retry.Header().Get("X-Idempotent-Replay") != "true" {
		t.Fatalf("retry status/headers = %d %#v", retry.Code, retry.Header())
	}
	if retryResource := decodeFeedbackResource(t, retry.Body.Bytes()); !reflect.DeepEqual(retryResource, firstResource) {
		t.Fatalf("retry changed committed resource\nfirst=%#v\nretry=%#v", firstResource, retryResource)
	}

	reused := putMobileFeedback(t, api, "op-1", append(firstBody, ' '))
	if reused.Code != http.StatusConflict {
		t.Fatalf("reused status = %d body=%s", reused.Code, reused.Body.String())
	}
	assertMobileErrorCode(t, reused.Body.Bytes(), "operation_id_reused")

	secondBody := validMobileFeedbackBody("feedback-1", "op-2", "bike-1")
	second := putMobileFeedback(t, api, "op-2", secondBody)
	secondResource := decodeFeedbackResource(t, second.Body.Bytes())
	if second.Code != http.StatusOK || secondResource.Revision != 2 || secondResource.ServerCreatedAt != firstResource.ServerCreatedAt {
		t.Fatalf("second resource = %#v status=%d", secondResource, second.Code)
	}

	api.close()
	reopened := newMobileFeedbackAPI(true, dbPath, func() time.Time { return now.Add(time.Minute) })
	t.Cleanup(reopened.close)
	if reopened.startupErr != nil {
		t.Fatal(reopened.startupErr)
	}
	afterRestart := putMobileFeedback(t, reopened, "op-2", secondBody)
	if got := decodeFeedbackResource(t, afterRestart.Body.Bytes()); !reflect.DeepEqual(got, secondResource) {
		t.Fatalf("restart retry changed resource\nwant=%#v\ngot=%#v", secondResource, got)
	}
}

func TestMobileFeedbackRejectsInvalidOrOversizedRequests(t *testing.T) {
	api := newMobileFeedbackAPI(true, filepath.Join(t.TempDir(), "feedback.db"), time.Now)
	t.Cleanup(api.close)
	if api.startupErr != nil {
		t.Fatal(api.startupErr)
	}

	cases := []struct {
		name string
		path string
		body []byte
		code int
	}{
		{name: "path mismatch", path: "different", body: validMobileFeedbackBody("feedback-1", "op-1", "bike-1"), code: http.StatusUnprocessableEntity},
		{name: "unknown field", path: "op-1", body: bytes.Replace(validMobileFeedbackBody("feedback-1", "op-1", "bike-1"), []byte(`"client_created_at"`), []byte(`"unexpected":true,"client_created_at"`), 1), code: http.StatusUnprocessableEntity},
		{name: "missing corpus candidate", path: "op-1", body: bytes.Replace(validMobileFeedbackBody("feedback-1", "op-1", "bike-1"), []byte(`"corpus_candidate":true,`), nil, 1), code: http.StatusUnprocessableEntity},
		{name: "missing nullable correction", path: "op-1", body: bytes.Replace(validMobileFeedbackBody("feedback-1", "op-1", "bike-1"), []byte(`"description_correction":null,`), nil, 1), code: http.StatusUnprocessableEntity},
		{name: "wrong taxonomy", path: "op-1", body: bytes.Replace(validMobileFeedbackBody("feedback-1", "op-1", "bike-1"), []byte(`"taxonomy_version":"1.0"`), []byte(`"taxonomy_version":"2.0"`), 1), code: http.StatusConflict},
		{name: "cannot tell mixed", path: "op-1", body: bytes.Replace(validMobileFeedbackBody("feedback-1", "op-1", "bike-1"), []byte(`"observed_event_types":["motorcycle_departed"]`), []byte(`"observed_event_types":["cannot_tell","walked_past"]`), 1), code: http.StatusUnprocessableEntity},
		{name: "oversized", path: "op-1", body: []byte(strings.Repeat("x", mobileFeedbackMaxBody+1)), code: http.StatusRequestEntityTooLarge},
	}
	for _, test := range cases {
		t.Run(test.name, func(t *testing.T) {
			recorder := putMobileFeedback(t, api, test.path, test.body)
			if recorder.Code != test.code {
				t.Fatalf("status = %d, want %d; body=%s", recorder.Code, test.code, recorder.Body.String())
			}
		})
	}
}

func TestMobileFeedbackIDCannotMoveBetweenEvents(t *testing.T) {
	api := newMobileFeedbackAPI(true, filepath.Join(t.TempDir(), "feedback.db"), time.Now)
	t.Cleanup(api.close)
	first := putMobileFeedback(t, api, "op-1", validMobileFeedbackBody("feedback-1", "op-1", "bike-1"))
	if first.Code != http.StatusOK {
		t.Fatalf("first status = %d body=%s", first.Code, first.Body.String())
	}
	second := putMobileFeedback(t, api, "op-2", validMobileFeedbackBody("feedback-1", "op-2", "bike-2"))
	if second.Code != http.StatusConflict {
		t.Fatalf("changed target status = %d body=%s", second.Code, second.Body.String())
	}
}

func putMobileFeedback(t *testing.T, api *mobileFeedbackAPI, operationID string, body []byte) *httptest.ResponseRecorder {
	t.Helper()
	request := httptest.NewRequest(http.MethodPut, "/api/v1/feedback/"+operationID, bytes.NewReader(body))
	request.SetPathValue("operation_id", operationID)
	recorder := httptest.NewRecorder()
	api.servePut(recorder, request)
	return recorder
}

func validMobileFeedbackBody(feedbackID, operationID, eventID string) []byte {
	return []byte(`{"schema":"swift-edge-vision.feedback/v1","feedback_id":"` + feedbackID + `","operation_id":"` + operationID + `","target":{"kind":"event","event_id":"` + eventID + `","event_etag":"event-v1"},"taxonomy_version":"1.0","label":{"should_alert":"yes","system_event_correctness":"correct","observed_event_types":["motorcycle_departed"],"motorcycle_state_before":"uncovered","motorcycle_state_after":"absent","certainty":"sure","clip_assessment":"good","description_assessment":"accurate","description_correction":null,"corpus_candidate":true,"notes":""},"client_created_at":"2026-01-04T14:59:00Z"}`)
}

func decodeFeedbackResource(t *testing.T, body []byte) mobileFeedbackResource {
	t.Helper()
	var resource mobileFeedbackResource
	if err := json.Unmarshal(body, &resource); err != nil {
		t.Fatal(err)
	}
	return resource
}

func assertMobileErrorCode(t *testing.T, body []byte, want string) {
	t.Helper()
	var envelope struct {
		Error struct {
			Code string `json:"code"`
		} `json:"error"`
	}
	if err := json.Unmarshal(body, &envelope); err != nil {
		t.Fatal(err)
	}
	if envelope.Error.Code != want {
		t.Fatalf("error code = %q, want %q", envelope.Error.Code, want)
	}
}
