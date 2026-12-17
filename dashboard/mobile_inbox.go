package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"
)

const (
	mobileInboxDispositionMaxBody = 4 << 10
	mobileInboxDispositionSchema  = "swift-edge-vision.inbox-disposition/v1"
)

type mobileInboxDispositionRequest struct {
	Schema          string `json:"schema"`
	OperationID     string `json:"operation_id"`
	EventKey        string `json:"event_key"`
	EventETag       string `json:"event_etag"`
	State           string `json:"state"`
	ClientCreatedAt string `json:"client_created_at"`
}

type mobileInboxDispositionResource struct {
	Schema                     string `json:"schema"`
	Revision                   int64  `json:"revision"`
	ETag                       string `json:"etag"`
	LastOperationID            string `json:"last_operation_id"`
	LastOperationPayloadSHA256 string `json:"last_operation_payload_sha256"`
	EventKey                   string `json:"event_key"`
	EventETag                  string `json:"event_etag"`
	State                      string `json:"state"`
	ClientCreatedAt            string `json:"client_created_at"`
	ServerCreatedAt            string `json:"server_created_at"`
	ServerUpdatedAt            string `json:"server_updated_at"`
}

type mobileInboxDispositionList struct {
	Schema string                           `json:"schema"`
	Items  []mobileInboxDispositionResource `json:"items"`
}

var errMobileInboxOperationReused = errors.New("inbox operation ID reused")

func (a *mobileFeedbackAPI) serveInboxDispositionPut(w http.ResponseWriter, r *http.Request) {
	if !a.mobileStateAvailable() {
		writeMobileError(w, http.StatusServiceUnavailable, "inbox_state_unavailable", true, "inbox synchronization is temporarily unavailable")
		return
	}
	body, err := readBoundedInboxDispositionBody(w, r)
	if err != nil {
		return
	}
	var request mobileInboxDispositionRequest
	decoder := json.NewDecoder(bytes.NewReader(body))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&request); err != nil || ensureJSONEOF(decoder) != nil {
		writeMobileError(w, http.StatusUnprocessableEntity, "validation_failed", false, "inbox disposition body must contain exactly one valid JSON object")
		return
	}
	if request.OperationID != r.PathValue("operation_id") {
		writeMobileError(w, http.StatusUnprocessableEntity, "validation_failed", false, "operation ID does not match the route")
		return
	}
	if err := validateMobileInboxDisposition(request); err != nil {
		writeMobileError(w, http.StatusUnprocessableEntity, "validation_failed", false, err.Error())
		return
	}

	resourceJSON, reused, err := a.commitInboxDisposition(r.Context(), request, body)
	if errors.Is(err, errMobileInboxOperationReused) {
		writeMobileError(w, http.StatusConflict, "operation_id_reused", false, "operation ID was already used for a different inbox disposition")
		return
	}
	if err != nil {
		writeMobileError(w, http.StatusServiceUnavailable, "inbox_state_unavailable", true, "inbox disposition could not be committed")
		return
	}
	var resource mobileInboxDispositionResource
	if err := json.Unmarshal(resourceJSON, &resource); err != nil {
		writeMobileError(w, http.StatusServiceUnavailable, "inbox_state_unavailable", true, "inbox disposition could not be read after commit")
		return
	}
	w.Header().Set("ETag", `"`+resource.ETag+`"`)
	if reused {
		w.Header().Set("X-Idempotent-Replay", "true")
	}
	writeMobileRawJSON(w, http.StatusOK, resourceJSON)
}

func (a *mobileFeedbackAPI) serveInboxDispositionList(w http.ResponseWriter, r *http.Request) {
	if !a.mobileStateAvailable() {
		writeMobileError(w, http.StatusServiceUnavailable, "inbox_state_unavailable", true, "inbox synchronization is temporarily unavailable")
		return
	}
	rows, err := a.db.QueryContext(r.Context(), `
SELECT response FROM inbox_disposition_current
ORDER BY json_extract(response, '$.server_updated_at') DESC, event_key ASC
LIMIT 5001`)
	if err != nil {
		writeMobileError(w, http.StatusServiceUnavailable, "inbox_state_unavailable", true, "inbox dispositions could not be read")
		return
	}
	defer rows.Close()
	items := make([]mobileInboxDispositionResource, 0)
	for rows.Next() {
		var body []byte
		if err := rows.Scan(&body); err != nil {
			writeMobileError(w, http.StatusServiceUnavailable, "inbox_state_unavailable", true, "inbox dispositions could not be read")
			return
		}
		var resource mobileInboxDispositionResource
		if err := json.Unmarshal(body, &resource); err != nil {
			writeMobileError(w, http.StatusServiceUnavailable, "inbox_state_unavailable", true, "inbox dispositions could not be decoded")
			return
		}
		items = append(items, resource)
	}
	if err := rows.Err(); err != nil || len(items) > 5000 {
		writeMobileError(w, http.StatusServiceUnavailable, "inbox_state_unavailable", true, "inbox disposition result is temporarily unavailable")
		return
	}
	writeMobileJSON(w, http.StatusOK, mobileInboxDispositionList{
		Schema: "swift-edge-vision.inbox-disposition-list/v1",
		Items:  items,
	})
}

func (a *mobileFeedbackAPI) mobileStateAvailable() bool {
	return a != nil && a.enabled && a.db != nil && a.startupErr == nil
}

func readBoundedInboxDispositionBody(w http.ResponseWriter, r *http.Request) ([]byte, error) {
	reader := http.MaxBytesReader(w, r.Body, mobileInboxDispositionMaxBody)
	body, err := io.ReadAll(reader)
	if err == nil {
		return body, nil
	}
	var tooLarge *http.MaxBytesError
	if errors.As(err, &tooLarge) {
		writeMobileError(w, http.StatusRequestEntityTooLarge, "validation_failed", false, "inbox disposition body exceeds 4 KiB")
	} else {
		writeMobileError(w, http.StatusBadRequest, "validation_failed", false, "inbox disposition body could not be read")
	}
	return nil, err
}

func validateMobileInboxDisposition(request mobileInboxDispositionRequest) error {
	if request.Schema != mobileInboxDispositionSchema {
		return fmt.Errorf("unsupported inbox disposition schema")
	}
	for name, value := range map[string]string{
		"operation_id": request.OperationID,
		"event_key":    request.EventKey,
		"event_etag":   request.EventETag,
	} {
		if strings.TrimSpace(value) == "" || len(value) > 512 {
			return fmt.Errorf("%s is missing or too long", name)
		}
	}
	if request.State != "dismissed" {
		return fmt.Errorf("state must be dismissed")
	}
	if _, err := time.Parse(time.RFC3339Nano, request.ClientCreatedAt); err != nil {
		return fmt.Errorf("client_created_at must be RFC3339")
	}
	return nil
}

func (a *mobileFeedbackAPI) commitInboxDisposition(
	ctx context.Context,
	request mobileInboxDispositionRequest,
	body []byte,
) ([]byte, bool, error) {
	digest := sha256.Sum256(body)
	digestString := hex.EncodeToString(digest[:])
	tx, err := a.db.BeginTx(ctx, nil)
	if err != nil {
		return nil, false, err
	}
	defer func() { _ = tx.Rollback() }()

	var storedBody, storedResponse []byte
	err = tx.QueryRowContext(ctx, `SELECT payload, response FROM inbox_disposition_operations WHERE operation_id = ?`, request.OperationID).Scan(&storedBody, &storedResponse)
	if err == nil {
		if !bytes.Equal(storedBody, body) {
			return nil, false, errMobileInboxOperationReused
		}
		return storedResponse, true, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return nil, false, err
	}

	var revision int64
	var serverCreatedAt string
	err = tx.QueryRowContext(ctx, `SELECT json_extract(response, '$.revision'), json_extract(response, '$.server_created_at') FROM inbox_disposition_current WHERE event_key = ?`, request.EventKey).Scan(&revision, &serverCreatedAt)
	if errors.Is(err, sql.ErrNoRows) {
		revision = 1
		serverCreatedAt = mobileTimestamp(a.now().UTC())
	} else if err != nil {
		return nil, false, err
	} else {
		revision++
	}
	serverUpdatedAt := mobileTimestamp(a.now().UTC())
	etagDigest := sha256.Sum256([]byte(fmt.Sprintf("%s:%d:%s", request.EventKey, revision, digestString)))
	resource := mobileInboxDispositionResource{
		Schema:                     "swift-edge-vision.inbox-disposition-resource/v1",
		Revision:                   revision,
		ETag:                       fmt.Sprintf("inbox-%s-v%d", hex.EncodeToString(etagDigest[:8]), revision),
		LastOperationID:            request.OperationID,
		LastOperationPayloadSHA256: digestString,
		EventKey:                   request.EventKey,
		EventETag:                  request.EventETag,
		State:                      request.State,
		ClientCreatedAt:            request.ClientCreatedAt,
		ServerCreatedAt:            serverCreatedAt,
		ServerUpdatedAt:            serverUpdatedAt,
	}
	resourceJSON, err := json.Marshal(resource)
	if err != nil {
		return nil, false, err
	}
	if _, err := tx.ExecContext(ctx, `INSERT INTO inbox_disposition_operations(operation_id, payload_sha256, payload, response) VALUES(?, ?, ?, ?)`, request.OperationID, digestString, body, resourceJSON); err != nil {
		return nil, false, err
	}
	if _, err := tx.ExecContext(ctx, `
INSERT INTO inbox_disposition_current(event_key, event_etag, response) VALUES(?, ?, ?)
ON CONFLICT(event_key) DO UPDATE SET event_etag = excluded.event_etag, response = excluded.response
`, request.EventKey, request.EventETag, resourceJSON); err != nil {
		return nil, false, err
	}
	if err := tx.Commit(); err != nil {
		return nil, false, err
	}
	return resourceJSON, false, nil
}
