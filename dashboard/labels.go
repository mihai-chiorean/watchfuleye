// labels.go — the detector's class names for the page.
//
// Detection frames carry class ids only. GET /api/labels returns the label
// file the detector uses (LABELS_PATH, one name per line, line N is class
// id N) so the overlay can name classes for any model. Without LABELS_PATH it
// answers 404 and the page keeps its built-in names for the default 11-class
// label set.
package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"os"
	"strings"
)

const labelsMaxBytes = 64 << 10

func (p *proxy) serveLabels(w http.ResponseWriter, _ *http.Request) {
	if p.cfg.labelsPath == "" {
		http.Error(w, "LABELS_PATH is not set", http.StatusNotFound)
		return
	}
	f, err := os.Open(p.cfg.labelsPath)
	if err != nil {
		slog.Warn("labels unavailable", "err", err)
		http.Error(w, "labels unavailable", http.StatusServiceUnavailable)
		return
	}
	defer f.Close()
	raw, err := io.ReadAll(io.LimitReader(f, labelsMaxBytes+1))
	if err != nil || len(raw) > labelsMaxBytes {
		http.Error(w, "labels unavailable", http.StatusServiceUnavailable)
		return
	}
	labels := []string{}
	scanner := bufio.NewScanner(bytes.NewReader(raw))
	for scanner.Scan() {
		labels = append(labels, strings.TrimSpace(scanner.Text()))
	}
	for len(labels) > 0 && labels[len(labels)-1] == "" {
		labels = labels[:len(labels)-1]
	}
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-cache")
	_ = json.NewEncoder(w).Encode(map[string]any{"labels": labels})
}
