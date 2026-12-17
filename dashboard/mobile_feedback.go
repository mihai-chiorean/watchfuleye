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
	"os"
	"path/filepath"
	"strings"
	"time"

	_ "github.com/ncruces/go-sqlite3/driver"
)

const (
	mobileFeedbackMaxBody = 16 << 10
	mobileFeedbackSchema  = "swift-edge-vision.feedback/v1"
	mobileTaxonomyVersion = "1.0"
)

type mobileFeedbackAPI struct {
	enabled    bool
	db         *sql.DB
	startupErr error
	now        func() time.Time
}

type mobileFeedbackRequest struct {
	Schema          string               `json:"schema"`
	FeedbackID      string               `json:"feedback_id"`
	OperationID     string               `json:"operation_id"`
	Target          mobileFeedbackTarget `json:"target"`
	TaxonomyVersion string               `json:"taxonomy_version"`
	Label           mobileFeedbackLabel  `json:"label"`
	ClientCreatedAt string               `json:"client_created_at"`
}

type mobileFeedbackTarget struct {
	Kind      string `json:"kind"`
	EventID   string `json:"event_id"`
	EventETag string `json:"event_etag"`
}

type mobileFeedbackLabel struct {
	ShouldAlert            string   `json:"should_alert"`
	SystemEventCorrectness string   `json:"system_event_correctness"`
	ObservedEventTypes     []string `json:"observed_event_types"`
	MotorcycleStateBefore  string   `json:"motorcycle_state_before"`
	MotorcycleStateAfter   string   `json:"motorcycle_state_after"`
	Certainty              string   `json:"certainty"`
	ClipAssessment         string   `json:"clip_assessment"`
	DescriptionAssessment  string   `json:"description_assessment"`
	DescriptionCorrection  *string  `json:"description_correction"`
	CorpusCandidate        bool     `json:"corpus_candidate"`
	Notes                  string   `json:"notes"`
}

type mobileFeedbackResource struct {
	Schema                     string                `json:"schema"`
	FeedbackID                 string                `json:"feedback_id"`
	Revision                   int64                 `json:"revision"`
	ETag                       string                `json:"etag"`
	LastOperationID            string                `json:"last_operation_id"`
	LastOperationPayloadSHA256 string                `json:"last_operation_payload_sha256"`
	Target                     mobileFeedbackTarget  `json:"target"`
	TaxonomyVersion            string                `json:"taxonomy_version"`
	Label                      mobileFeedbackLabel   `json:"label"`
	ClientCreatedAt            string                `json:"client_created_at"`
	ServerCreatedAt            string                `json:"server_created_at"`
	ServerUpdatedAt            string                `json:"server_updated_at"`
	Labeler                    mobileFeedbackLabeler `json:"labeler"`
}

type mobileFeedbackLabeler struct {
	Kind string `json:"kind"`
	ID   string `json:"id"`
}

func newMobileFeedbackAPI(enabled bool, path string, now func() time.Time) *mobileFeedbackAPI {
	a := &mobileFeedbackAPI{enabled: enabled, now: now}
	if !enabled {
		return a
	}
	directory := filepath.Dir(path)
	if err := os.MkdirAll(directory, 0o700); err != nil {
		a.startupErr = fmt.Errorf("create feedback directory: %w", err)
		return a
	}
	if err := os.Chmod(directory, 0o700); err != nil {
		a.startupErr = fmt.Errorf("protect feedback directory: %w", err)
		return a
	}
	db, err := sql.Open("sqlite3", mobileFeedbackDSN(path))
	if err != nil {
		a.startupErr = fmt.Errorf("open feedback database: %w", err)
		return a
	}
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)
	if err := initializeMobileFeedbackDB(db); err != nil {
		_ = db.Close()
		a.startupErr = err
		return a
	}
	if err := os.Chmod(path, 0o600); err != nil {
		_ = db.Close()
		a.startupErr = fmt.Errorf("protect feedback database: %w", err)
		return a
	}
	a.db = db
	return a
}

func mobileFeedbackDSN(path string) string {
	return "file:" + path + "?_pragma=busy_timeout(5000)&_pragma=journal_mode(wal)&_pragma=synchronous(full)"
}

func initializeMobileFeedbackDB(db *sql.DB) error {
	const schemaV1 = `
CREATE TABLE IF NOT EXISTS feedback_operations (
  operation_id TEXT PRIMARY KEY,
  payload_sha256 TEXT NOT NULL,
  payload BLOB NOT NULL,
  response BLOB NOT NULL
);
CREATE TABLE IF NOT EXISTS feedback_current (
  feedback_id TEXT PRIMARY KEY,
  revision INTEGER NOT NULL CHECK (revision >= 1),
  event_id TEXT NOT NULL,
  response BLOB NOT NULL
);
PRAGMA user_version = 1;
`
	const schemaV2 = `
CREATE TABLE inbox_disposition_operations (
  operation_id TEXT PRIMARY KEY,
  payload_sha256 TEXT NOT NULL,
  payload BLOB NOT NULL,
  response BLOB NOT NULL
);
CREATE TABLE inbox_disposition_current (
  event_key TEXT PRIMARY KEY,
  event_etag TEXT NOT NULL,
  response BLOB NOT NULL
);
PRAGMA user_version = 2;
`
	var version int
	if err := db.QueryRow(`PRAGMA user_version`).Scan(&version); err != nil {
		return fmt.Errorf("read feedback database version: %w", err)
	}
	if version > 2 {
		return fmt.Errorf("mobile state database schema v%d is newer than supported v2", version)
	}
	if version == 0 {
		var existing int
		if err := db.QueryRow(`SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name IN ('feedback_operations', 'feedback_current')`).Scan(&existing); err != nil {
			return fmt.Errorf("probe feedback database: %w", err)
		}
		if existing != 0 {
			return fmt.Errorf("feedback database is unversioned but contains feedback tables")
		}
		if _, err := db.Exec(schemaV1); err != nil {
			return fmt.Errorf("initialize feedback database: %w", err)
		}
		version = 1
	}
	if version == 1 {
		if _, err := db.Exec(schemaV2); err != nil {
			return fmt.Errorf("migrate mobile state database to v2: %w", err)
		}
	}
	for _, table := range []string{"feedback_operations", "feedback_current", "inbox_disposition_operations", "inbox_disposition_current"} {
		var count int
		if err := db.QueryRow(`SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = ?`, table).Scan(&count); err != nil || count != 1 {
			if err != nil {
				return fmt.Errorf("validate feedback table %s: %w", table, err)
			}
			return fmt.Errorf("validate feedback table %s: missing", table)
		}
	}
	if _, err := db.Exec(`SELECT operation_id, payload_sha256, payload, response FROM feedback_operations LIMIT 0`); err != nil {
		return fmt.Errorf("validate feedback operations schema: %w", err)
	}
	if _, err := db.Exec(`SELECT feedback_id, revision, event_id, response FROM feedback_current LIMIT 0`); err != nil {
		return fmt.Errorf("validate current feedback schema: %w", err)
	}
	if _, err := db.Exec(`SELECT operation_id, payload_sha256, payload, response FROM inbox_disposition_operations LIMIT 0`); err != nil {
		return fmt.Errorf("validate inbox disposition operations schema: %w", err)
	}
	if _, err := db.Exec(`SELECT event_key, event_etag, response FROM inbox_disposition_current LIMIT 0`); err != nil {
		return fmt.Errorf("validate current inbox disposition schema: %w", err)
	}
	return nil
}

func (a *mobileFeedbackAPI) close() {
	if a != nil && a.db != nil {
		_ = a.db.Close()
	}
}

func (a *mobileFeedbackAPI) currentForEvent(ctx context.Context, eventID string) (*mobileFeedbackResource, error) {
	if a == nil || !a.enabled {
		return nil, nil
	}
	if a.db == nil || a.startupErr != nil {
		return nil, fmt.Errorf("feedback storage unavailable")
	}
	var body []byte
	err := a.db.QueryRowContext(ctx, `
SELECT response FROM feedback_current
WHERE event_id = ?
ORDER BY json_extract(response, '$.server_updated_at') DESC, feedback_id ASC
LIMIT 1`, eventID).Scan(&body)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var resource mobileFeedbackResource
	if err := json.Unmarshal(body, &resource); err != nil || resource.Target.EventID != eventID {
		return nil, fmt.Errorf("stored feedback projection is invalid")
	}
	return &resource, nil
}

func (a *mobileFeedbackAPI) servePut(w http.ResponseWriter, r *http.Request) {
	if a == nil || !a.enabled || a.db == nil || a.startupErr != nil {
		writeMobileError(w, http.StatusServiceUnavailable, "feedback_unavailable", true, "feedback synchronization is temporarily unavailable")
		return
	}
	body, err := readBoundedFeedbackBody(w, r)
	if err != nil {
		return
	}
	var request mobileFeedbackRequest
	decoder := json.NewDecoder(bytes.NewReader(body))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&request); err != nil {
		writeMobileError(w, http.StatusUnprocessableEntity, "validation_failed", false, "feedback body is not valid JSON")
		return
	}
	if err := ensureJSONEOF(decoder); err != nil {
		writeMobileError(w, http.StatusUnprocessableEntity, "validation_failed", false, "feedback body must contain exactly one JSON object")
		return
	}
	if err := validateFeedbackRequiredFields(body); err != nil {
		writeMobileError(w, http.StatusUnprocessableEntity, "validation_failed", false, err.Error())
		return
	}
	if request.OperationID != r.PathValue("operation_id") {
		writeMobileError(w, http.StatusUnprocessableEntity, "validation_failed", false, "operation ID does not match the route")
		return
	}
	if request.TaxonomyVersion != mobileTaxonomyVersion {
		writeMobileError(w, http.StatusConflict, "taxonomy_version_mismatch", false, "feedback taxonomy version is not supported")
		return
	}
	if err := validateMobileFeedback(request); err != nil {
		writeMobileError(w, http.StatusUnprocessableEntity, "validation_failed", false, err.Error())
		return
	}

	resourceJSON, reused, err := a.commit(r.Context(), request, body)
	if errors.Is(err, errMobileOperationReused) {
		writeMobileError(w, http.StatusConflict, "operation_id_reused", false, "operation ID was already used for different feedback")
		return
	}
	if errors.Is(err, errMobileFeedbackTargetChanged) {
		writeMobileError(w, http.StatusConflict, "feedback_target_changed", false, "feedback ID cannot move to a different event")
		return
	}
	if err != nil {
		writeMobileError(w, http.StatusServiceUnavailable, "feedback_unavailable", true, "feedback could not be committed")
		return
	}
	var resource mobileFeedbackResource
	if err := json.Unmarshal(resourceJSON, &resource); err != nil {
		writeMobileError(w, http.StatusServiceUnavailable, "feedback_unavailable", true, "feedback could not be read after commit")
		return
	}
	w.Header().Set("ETag", `"`+resource.ETag+`"`)
	if reused {
		w.Header().Set("X-Idempotent-Replay", "true")
	}
	writeMobileRawJSON(w, http.StatusOK, resourceJSON)
}

func readBoundedFeedbackBody(w http.ResponseWriter, r *http.Request) ([]byte, error) {
	reader := http.MaxBytesReader(w, r.Body, mobileFeedbackMaxBody)
	body, err := io.ReadAll(reader)
	if err != nil {
		var tooLarge *http.MaxBytesError
		if errors.As(err, &tooLarge) {
			writeMobileError(w, http.StatusRequestEntityTooLarge, "validation_failed", false, "feedback body exceeds 16 KiB")
		} else {
			writeMobileError(w, http.StatusBadRequest, "validation_failed", false, "feedback body could not be read")
		}
		return nil, err
	}
	return body, nil
}

func ensureJSONEOF(decoder *json.Decoder) error {
	var extra any
	err := decoder.Decode(&extra)
	if errors.Is(err, io.EOF) {
		return nil
	}
	if err == nil {
		return fmt.Errorf("extra JSON value")
	}
	return err
}

func validateMobileFeedback(request mobileFeedbackRequest) error {
	if request.Schema != mobileFeedbackSchema {
		return fmt.Errorf("unsupported feedback schema")
	}
	for name, value := range map[string]string{
		"feedback_id":  request.FeedbackID,
		"operation_id": request.OperationID,
		"event_id":     request.Target.EventID,
		"event_etag":   request.Target.EventETag,
	} {
		if strings.TrimSpace(value) == "" || len(value) > 512 {
			return fmt.Errorf("%s is missing or too long", name)
		}
	}
	if request.Target.Kind != "event" {
		return fmt.Errorf("target kind must be event")
	}
	if _, err := time.Parse(time.RFC3339Nano, request.ClientCreatedAt); err != nil {
		return fmt.Errorf("client_created_at must be RFC3339")
	}
	if len(request.Label.Notes) > 4096 {
		return fmt.Errorf("notes are too long")
	}
	if request.Label.DescriptionCorrection != nil {
		trimmed := strings.TrimSpace(*request.Label.DescriptionCorrection)
		if trimmed == "" || len(*request.Label.DescriptionCorrection) > 4096 {
			return fmt.Errorf("description correction is empty or too long")
		}
		if request.Label.DescriptionAssessment != "partly_accurate" && request.Label.DescriptionAssessment != "wrong" {
			return fmt.Errorf("description correction does not match its assessment")
		}
	}
	if !member(request.Label.ShouldAlert, "yes", "no", "unsure") ||
		!member(request.Label.SystemEventCorrectness, "correct", "partly_correct", "incorrect", "not_applicable") ||
		!member(request.Label.MotorcycleStateBefore, "covered", "uncovered", "absent", "unknown") ||
		!member(request.Label.MotorcycleStateAfter, "covered", "uncovered", "absent", "unknown") ||
		!member(request.Label.Certainty, "sure", "unsure") ||
		!member(request.Label.ClipAssessment, "good", "wrong", "partial", "missing", "not_applicable") ||
		!member(request.Label.DescriptionAssessment, "accurate", "partly_accurate", "wrong", "not_applicable") {
		return fmt.Errorf("feedback contains an unsupported taxonomy value")
	}
	if len(request.Label.ObservedEventTypes) == 0 || len(request.Label.ObservedEventTypes) > 12 {
		return fmt.Errorf("observed_event_types must contain 1 through 12 values")
	}
	seen := make(map[string]struct{}, len(request.Label.ObservedEventTypes))
	for _, value := range request.Label.ObservedEventTypes {
		if !member(value, "walked_past", "near_motorcycle", "contacted_motorcycle", "cover_removed", "cover_replaced", "mounted", "motorcycle_departed", "motorcycle_returned", "vehicle_passed", "light_weather_camera_change", "other", "cannot_tell") {
			return fmt.Errorf("observed_event_types contains an unsupported value")
		}
		if _, ok := seen[value]; ok {
			return fmt.Errorf("observed_event_types contains a duplicate")
		}
		seen[value] = struct{}{}
	}
	if _, ok := seen["cannot_tell"]; ok && len(seen) != 1 {
		return fmt.Errorf("cannot_tell must be the only observed event type")
	}
	if _, ok := seen["other"]; ok && strings.TrimSpace(request.Label.Notes) == "" {
		return fmt.Errorf("other requires notes")
	}
	return nil
}

func validateFeedbackRequiredFields(body []byte) error {
	var root map[string]json.RawMessage
	if err := json.Unmarshal(body, &root); err != nil || root == nil {
		return fmt.Errorf("feedback body must be an object")
	}
	if err := requireJSONMembers(root, false, "schema", "feedback_id", "operation_id", "target", "taxonomy_version", "label", "client_created_at"); err != nil {
		return err
	}
	var target map[string]json.RawMessage
	if err := json.Unmarshal(root["target"], &target); err != nil || target == nil {
		return fmt.Errorf("target must be an object")
	}
	if err := requireJSONMembers(target, false, "kind", "event_id", "event_etag"); err != nil {
		return fmt.Errorf("target: %w", err)
	}
	var label map[string]json.RawMessage
	if err := json.Unmarshal(root["label"], &label); err != nil || label == nil {
		return fmt.Errorf("label must be an object")
	}
	if err := requireJSONMembers(label, false, "should_alert", "system_event_correctness", "observed_event_types", "motorcycle_state_before", "motorcycle_state_after", "certainty", "clip_assessment", "description_assessment", "corpus_candidate", "notes"); err != nil {
		return fmt.Errorf("label: %w", err)
	}
	if err := requireJSONMembers(label, true, "description_correction"); err != nil {
		return fmt.Errorf("label: %w", err)
	}
	return nil
}

func requireJSONMembers(object map[string]json.RawMessage, nullable bool, members ...string) error {
	for _, member := range members {
		value, ok := object[member]
		if !ok || (!nullable && bytes.Equal(bytes.TrimSpace(value), []byte("null"))) {
			return fmt.Errorf("%s is required", member)
		}
	}
	return nil
}

func member(value string, allowed ...string) bool {
	for _, candidate := range allowed {
		if value == candidate {
			return true
		}
	}
	return false
}

var (
	errMobileOperationReused       = errors.New("operation ID reused")
	errMobileFeedbackTargetChanged = errors.New("feedback target changed")
)

func (a *mobileFeedbackAPI) commit(ctx context.Context, request mobileFeedbackRequest, body []byte) ([]byte, bool, error) {
	digest := sha256.Sum256(body)
	digestString := hex.EncodeToString(digest[:])
	tx, err := a.db.BeginTx(ctx, nil)
	if err != nil {
		return nil, false, err
	}
	defer func() { _ = tx.Rollback() }()

	var storedBody, storedResponse []byte
	err = tx.QueryRowContext(ctx, `SELECT payload, response FROM feedback_operations WHERE operation_id = ?`, request.OperationID).Scan(&storedBody, &storedResponse)
	if err == nil {
		if !bytes.Equal(storedBody, body) {
			return nil, false, errMobileOperationReused
		}
		return storedResponse, true, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return nil, false, err
	}

	var revision int64
	var serverCreatedAt string
	var existingEventID string
	err = tx.QueryRowContext(ctx, `SELECT revision, event_id, json_extract(response, '$.server_created_at') FROM feedback_current WHERE feedback_id = ?`, request.FeedbackID).Scan(&revision, &existingEventID, &serverCreatedAt)
	if errors.Is(err, sql.ErrNoRows) {
		revision = 1
		serverCreatedAt = mobileTimestamp(a.now().UTC())
	} else if err != nil {
		return nil, false, err
	} else {
		if existingEventID != request.Target.EventID {
			return nil, false, errMobileFeedbackTargetChanged
		}
		revision++
	}
	serverUpdatedAt := mobileTimestamp(a.now().UTC())
	etagSeed := fmt.Sprintf("%s:%d:%s", request.FeedbackID, revision, digestString)
	etagDigest := sha256.Sum256([]byte(etagSeed))
	resource := mobileFeedbackResource{
		Schema:                     "swift-edge-vision.feedback-resource/v1",
		FeedbackID:                 request.FeedbackID,
		Revision:                   revision,
		ETag:                       fmt.Sprintf("feedback-%s-v%d", hex.EncodeToString(etagDigest[:8]), revision),
		LastOperationID:            request.OperationID,
		LastOperationPayloadSHA256: digestString,
		Target:                     request.Target,
		TaxonomyVersion:            request.TaxonomyVersion,
		Label:                      request.Label,
		ClientCreatedAt:            request.ClientCreatedAt,
		ServerCreatedAt:            serverCreatedAt,
		ServerUpdatedAt:            serverUpdatedAt,
		Labeler:                    mobileFeedbackLabeler{Kind: "owner", ID: "owner"},
	}
	resourceJSON, err := json.Marshal(resource)
	if err != nil {
		return nil, false, err
	}
	if _, err := tx.ExecContext(ctx, `INSERT INTO feedback_operations(operation_id, payload_sha256, payload, response) VALUES(?, ?, ?, ?)`, request.OperationID, digestString, body, resourceJSON); err != nil {
		return nil, false, err
	}
	if _, err := tx.ExecContext(ctx, `
INSERT INTO feedback_current(feedback_id, revision, event_id, response) VALUES(?, ?, ?, ?)
ON CONFLICT(feedback_id) DO UPDATE SET revision = excluded.revision, event_id = excluded.event_id, response = excluded.response
`, request.FeedbackID, revision, request.Target.EventID, resourceJSON); err != nil {
		return nil, false, err
	}
	if err := tx.Commit(); err != nil {
		return nil, false, err
	}
	return resourceJSON, false, nil
}

func writeMobileRawJSON(w http.ResponseWriter, status int, body []byte) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("Pragma", "no-cache")
	w.WriteHeader(status)
	_, _ = w.Write(append(body, '\n'))
}
