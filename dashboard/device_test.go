package main

import (
	"bytes"
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
)

type memoryPersistentZoneStore struct {
	mu      sync.Mutex
	current []byte
	backup  []byte
}

func (s *memoryPersistentZoneStore) Read(_ context.Context, _ config) ([]byte, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]byte(nil), s.current...), nil
}

func (s *memoryPersistentZoneStore) CompareAndSwap(_ context.Context, _ config, base zoneAck, next []byte, expected zoneAck) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	actual, err := zoneAckForBytes(s.current)
	if err != nil {
		return err
	}
	if actual != base {
		return errPersistentZoneConflict
	}
	nextAck, err := zoneAckForBytes(next)
	if err != nil || nextAck != expected || expected.Revision != base.Revision+1 {
		return errPersistentZoneConflict
	}
	s.backup = append([]byte(nil), s.current...)
	s.current = append([]byte(nil), next...)
	return nil
}

func TestDecodeConsumerAckRequiresExactZoneSpec(t *testing.T) {
	expected := zoneAck{
		Schema:        "swift-edge-vision.zone-spec/v1",
		Revision:      7,
		ContentSHA256: "abc123",
		CameraID:      "camera1",
	}
	body := []byte(`{"level":"valid","reason":"registered","zone_spec":{"schema":"swift-edge-vision.zone-spec/v1","revision":7,"content_sha256":"abc123","camera_id":"camera1"}}`)
	got := decodeConsumerAck("detector", body, expected)
	if !got.Loaded || got.Error != "" || got.Ack != expected || got.SceneLevel != "valid" || got.SceneReason != "registered" {
		t.Fatalf("exact ack rejected: %+v", got)
	}
	notifierBody := []byte(`{"zone_spec":{"schema":"swift-edge-vision.zone-spec/v1","revision":7,"content_sha256":"abc123","camera_id":"camera1"},"scene_validity":{"level":"invalid","reason":"detector_invalid:large_translation_detected"}}`)
	notifier := decodeConsumerAck("notifier", notifierBody, expected)
	if !notifier.Loaded || notifier.SceneLevel != "invalid" || notifier.SceneReason == "" {
		t.Fatalf("nested notifier scene status not decoded: %+v", notifier)
	}

	mismatch := decodeConsumerAck("notifier", body, zoneAck{
		Schema:        expected.Schema,
		Revision:      expected.Revision,
		ContentSHA256: "different",
		CameraID:      expected.CameraID,
	})
	if mismatch.Loaded || mismatch.Error == "" {
		t.Fatalf("hash mismatch accepted: %+v", mismatch)
	}
}

func TestDeviceUpdateCompleteRequiresPersistentFileAndTwoAcks(t *testing.T) {
	expected := zoneAck{Revision: 3}
	result := deviceUpdateResult{
		PersistentFile: true,
		Expected:       expected,
		Consumers: []consumerUpdate{
			{Name: "detector", Loaded: true, Ack: expected},
			{Name: "notifier", Loaded: true, Ack: expected},
		},
	}
	if !result.complete() {
		t.Fatal("complete exact acknowledgements were rejected")
	}
	result.Consumers[1].Loaded = false
	if result.complete() {
		t.Fatal("partial acknowledgements reported complete")
	}
}

func TestPersistentZoneStoreCASRejectsStaleBaseWithoutTouchingBackup(t *testing.T) {
	baseBody := []byte(validTestZoneSpec)
	base, err := zoneAckForBytes(baseBody)
	if err != nil {
		t.Fatal(err)
	}
	nextBody := []byte(strings.Replace(validTestZoneSpec, `"revision":1`, `"revision":2`, 1))
	next, err := zoneAckForBytes(nextBody)
	if err != nil {
		t.Fatal(err)
	}
	store := &memoryPersistentZoneStore{current: append([]byte(nil), baseBody...)}
	if err := store.CompareAndSwap(context.Background(), config{}, base, nextBody, next); err != nil {
		t.Fatalf("initial CAS: %v", err)
	}
	installed := append([]byte(nil), store.current...)
	backup := append([]byte(nil), store.backup...)
	if err := store.CompareAndSwap(context.Background(), config{}, base, nextBody, next); !errors.Is(err, errPersistentZoneConflict) {
		t.Fatalf("stale CAS error = %v", err)
	}
	if !bytes.Equal(store.current, installed) || !bytes.Equal(store.backup, backup) || !bytes.Equal(backup, baseBody) {
		t.Fatal("stale CAS changed persistent current or last-good backup")
	}
}

func TestZoneSpecPathValidation(t *testing.T) {
	tests := []struct {
		name    string
		path    string
		wantErr bool
	}{
		{name: "compose default", path: "/data/scene/zones.json"},
		{name: "other absolute path", path: "/srv/edge/scene/zones.json"},
		{name: "relative", path: "data/scene/zones.json", wantErr: true},
		{name: "root", path: "/", wantErr: true},
		{name: "not clean", path: "/srv/edge/../scene/zones.json", wantErr: true},
		{name: "control character", path: "/srv/scene/zo\nnes.json", wantErr: true},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			err := validateZoneSpecPath(tc.path)
			if (err != nil) != tc.wantErr {
				t.Fatalf("validateZoneSpecPath(%q) error = %v, wantErr %v", tc.path, err, tc.wantErr)
			}
		})
	}
}

func TestFileZoneStoreQuotesPathAndPreservesBackup(t *testing.T) {
	root := t.TempDir()
	zonePath := filepath.Join(root, "scene dir", "zones'; touch PWNED; #.json")
	if err := os.MkdirAll(filepath.Dir(zonePath), 0o755); err != nil {
		t.Fatal(err)
	}
	baseBody := []byte(validTestZoneSpec)
	if err := os.WriteFile(zonePath, baseBody, 0o644); err != nil {
		t.Fatal(err)
	}
	base, err := zoneAckForBytes(baseBody)
	if err != nil {
		t.Fatal(err)
	}
	cfg := config{zoneSpecPath: zonePath}
	store := fileZoneStore{}

	readBody, err := store.Read(context.Background(), cfg)
	if err != nil || !bytes.Equal(readBody, baseBody) {
		t.Fatalf("read error = %v, body match = %v", err, bytes.Equal(readBody, baseBody))
	}

	nextBody := []byte(strings.Replace(validTestZoneSpec, `"revision":1`, `"revision":2`, 1))
	next, err := zoneAckForBytes(nextBody)
	if err != nil {
		t.Fatal(err)
	}
	if err := store.CompareAndSwap(context.Background(), cfg, base, nextBody, next); err != nil {
		t.Fatalf("quoted CAS failed: %v", err)
	}
	installed, err := os.ReadFile(zonePath)
	if err != nil || !bytes.Equal(installed, nextBody) {
		t.Fatalf("zone file not replaced: err=%v", err)
	}
	backup, err := os.ReadFile(zonePath + ".bak")
	if err != nil || !bytes.Equal(backup, baseBody) {
		t.Fatalf("backup not preserved: err=%v", err)
	}
	if _, err := os.Stat(filepath.Join(root, "PWNED")); !os.IsNotExist(err) {
		t.Fatalf("path escaped shell quoting: stat error = %v", err)
	}
	// The same base again is now stale.
	if err := store.CompareAndSwap(context.Background(), cfg, base, nextBody, next); !errors.Is(err, errPersistentZoneConflict) {
		t.Fatalf("stale CAS error = %v, want conflict", err)
	}
}

func TestFileZoneStoreWithoutPathIsDisabled(t *testing.T) {
	store := fileZoneStore{}
	if _, err := store.Read(context.Background(), config{}); err != errZoneEditingDisabled {
		t.Fatalf("Read without ZONE_SPEC_PATH = %v", err)
	}
	if err := store.CompareAndSwap(context.Background(), config{}, zoneAck{}, nil, zoneAck{}); err != errZoneEditingDisabled {
		t.Fatalf("CompareAndSwap without ZONE_SPEC_PATH = %v", err)
	}
}
