package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"testing"
)

func TestLabelsServesTheDetectorLabelFile(t *testing.T) {
	cfg := newTestConfig(t, "", "")
	cfg.labelsPath = filepath.Join(t.TempDir(), "labels.txt")
	if err := os.WriteFile(cfg.labelsPath, []byte("person\nbicycle\ncar\n\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	mux := buildMux(cfg, newAuthMiddleware(cfg))
	w := httptest.NewRecorder()
	mux.ServeHTTP(w, httptest.NewRequest(http.MethodGet, "/api/labels", nil))
	var body struct {
		Labels []string `json:"labels"`
	}
	if err := json.Unmarshal(w.Body.Bytes(), &body); err != nil || w.Code != http.StatusOK {
		t.Fatalf("GET /api/labels = %d %s", w.Code, w.Body.String())
	}
	if want := []string{"person", "bicycle", "car"}; !reflect.DeepEqual(body.Labels, want) {
		t.Fatalf("labels = %v, want %v", body.Labels, want)
	}

	cfg.labelsPath = ""
	mux = buildMux(cfg, newAuthMiddleware(cfg))
	w = httptest.NewRecorder()
	mux.ServeHTTP(w, httptest.NewRequest(http.MethodGet, "/api/labels", nil))
	if w.Code != http.StatusNotFound {
		t.Fatalf("without LABELS_PATH = %d, want 404", w.Code)
	}
}
