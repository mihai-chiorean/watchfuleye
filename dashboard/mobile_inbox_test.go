package main

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
	"time"
)

func TestMobileInboxDispositionPersistsWithoutDeletingEventTruth(t *testing.T) {
	now := time.Date(2026, 1, 4, 22, 0, 0, 0, time.UTC)
	api := newMobileFeedbackAPI(true, filepath.Join(t.TempDir(), "mobile-state.db"), func() time.Time { return now })
	t.Cleanup(api.close)
	body := inboxDispositionBody("op-1", "event-key-1", "event-etag-1")

	response := putMobileInboxDisposition(api, "op-1", body)
	if response.Code != http.StatusOK {
		t.Fatalf("PUT status = %d, body = %s", response.Code, response.Body.String())
	}
	var resource mobileInboxDispositionResource
	if err := json.Unmarshal(response.Body.Bytes(), &resource); err != nil {
		t.Fatal(err)
	}
	if resource.EventKey != "event-key-1" || resource.EventETag != "event-etag-1" || resource.State != "dismissed" || resource.Revision != 1 {
		t.Fatalf("unexpected resource: %#v", resource)
	}

	request := httptest.NewRequest(http.MethodGet, "/api/v1/inbox/dispositions", nil)
	listResponse := httptest.NewRecorder()
	api.serveInboxDispositionList(listResponse, request)
	if listResponse.Code != http.StatusOK {
		t.Fatalf("GET status = %d, body = %s", listResponse.Code, listResponse.Body.String())
	}
	var list mobileInboxDispositionList
	if err := json.Unmarshal(listResponse.Body.Bytes(), &list); err != nil {
		t.Fatal(err)
	}
	if len(list.Items) != 1 || list.Items[0].EventKey != "event-key-1" {
		t.Fatalf("unexpected list: %#v", list)
	}

	var feedbackRows int
	if err := api.db.QueryRow(`SELECT COUNT(*) FROM feedback_current`).Scan(&feedbackRows); err != nil {
		t.Fatal(err)
	}
	if feedbackRows != 0 {
		t.Fatalf("discard created %d labeling feedback rows", feedbackRows)
	}
}

func TestMobileInboxDispositionIsExactByteIdempotent(t *testing.T) {
	api := newMobileFeedbackAPI(true, filepath.Join(t.TempDir(), "mobile-state.db"), time.Now)
	t.Cleanup(api.close)
	body := inboxDispositionBody("op-1", "event-key-1", "event-etag-1")
	first := putMobileInboxDisposition(api, "op-1", body)
	second := putMobileInboxDisposition(api, "op-1", body)
	if first.Code != http.StatusOK || second.Code != http.StatusOK {
		t.Fatalf("idempotent statuses = %d, %d", first.Code, second.Code)
	}
	if second.Header().Get("X-Idempotent-Replay") != "true" || first.Body.String() != second.Body.String() {
		t.Fatalf("idempotent replay changed response")
	}

	reused := putMobileInboxDisposition(api, "op-1", inboxDispositionBody("op-1", "event-key-2", "event-etag-2"))
	if reused.Code != http.StatusConflict {
		t.Fatalf("reused operation status = %d, want 409", reused.Code)
	}
}

func TestMobileInboxDispositionValidationAndDisabledState(t *testing.T) {
	disabled := newMobileFeedbackAPI(false, filepath.Join(t.TempDir(), "mobile-state.db"), time.Now)
	response := putMobileInboxDisposition(disabled, "op-1", inboxDispositionBody("op-1", "event-key-1", "event-etag-1"))
	if response.Code != http.StatusServiceUnavailable {
		t.Fatalf("disabled status = %d, want 503", response.Code)
	}

	enabled := newMobileFeedbackAPI(true, filepath.Join(t.TempDir(), "mobile-state.db"), time.Now)
	t.Cleanup(enabled.close)
	cases := []struct {
		name string
		path string
		body []byte
	}{
		{name: "route mismatch", path: "different", body: inboxDispositionBody("op-1", "event-key-1", "event-etag-1")},
		{name: "unsupported state", path: "op-1", body: []byte(`{"schema":"swift-edge-vision.inbox-disposition/v1","operation_id":"op-1","event_key":"event-key-1","event_etag":"event-etag-1","state":"deleted","client_created_at":"2026-01-04T22:00:00Z"}`)},
		{name: "unknown field", path: "op-1", body: []byte(`{"schema":"swift-edge-vision.inbox-disposition/v1","operation_id":"op-1","event_key":"event-key-1","event_etag":"event-etag-1","state":"dismissed","client_created_at":"2026-01-04T22:00:00Z","delete":true}`)},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			result := putMobileInboxDisposition(enabled, tc.path, tc.body)
			if result.Code != http.StatusUnprocessableEntity {
				t.Fatalf("status = %d, body = %s", result.Code, result.Body.String())
			}
		})
	}
}

func TestMobileStateDatabaseMigratesFeedbackV1(t *testing.T) {
	path := filepath.Join(t.TempDir(), "mobile-state.db")
	db, err := sql.Open("sqlite3", mobileFeedbackDSN(path))
	if err != nil {
		t.Fatal(err)
	}
	_, err = db.Exec(`
CREATE TABLE feedback_operations (operation_id TEXT PRIMARY KEY, payload_sha256 TEXT NOT NULL, payload BLOB NOT NULL, response BLOB NOT NULL);
CREATE TABLE feedback_current (feedback_id TEXT PRIMARY KEY, revision INTEGER NOT NULL, event_id TEXT NOT NULL, response BLOB NOT NULL);
PRAGMA user_version = 1;`)
	if err != nil {
		t.Fatal(err)
	}
	if err := db.Close(); err != nil {
		t.Fatal(err)
	}

	api := newMobileFeedbackAPI(true, path, time.Now)
	t.Cleanup(api.close)
	if api.startupErr != nil {
		t.Fatal(api.startupErr)
	}
	var version int
	if err := api.db.QueryRowContext(context.Background(), `PRAGMA user_version`).Scan(&version); err != nil {
		t.Fatal(err)
	}
	if version != 2 {
		t.Fatalf("schema version = %d, want 2", version)
	}
}

func putMobileInboxDisposition(api *mobileFeedbackAPI, operationID string, body []byte) *httptest.ResponseRecorder {
	request := httptest.NewRequest(http.MethodPut, "/api/v1/inbox/dispositions/"+operationID, bytes.NewReader(body))
	request.SetPathValue("operation_id", operationID)
	response := httptest.NewRecorder()
	api.serveInboxDispositionPut(response, request)
	return response
}

func inboxDispositionBody(operationID, eventKey, eventETag string) []byte {
	body, err := json.Marshal(mobileInboxDispositionRequest{
		Schema:          mobileInboxDispositionSchema,
		OperationID:     operationID,
		EventKey:        eventKey,
		EventETag:       eventETag,
		State:           "dismissed",
		ClientCreatedAt: "2026-01-04T22:00:00Z",
	})
	if err != nil {
		panic(err)
	}
	return body
}
