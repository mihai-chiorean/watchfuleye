// device.go — zone file replacement and consumer acknowledgements.
//
// The detector and the notifier load the same zone file. The dashboard edits
// it in place with a compare-and-swap (a short POSIX sh script, so the lock
// and the checks are the same whoever runs them), then asks both services to
// reload it and checks that each acknowledges the exact revision and hash.
package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

type zoneAck struct {
	Schema        string `json:"schema"`
	Revision      int    `json:"revision"`
	ContentSHA256 string `json:"content_sha256"`
	CameraID      string `json:"camera_id"`
}

type consumerUpdate struct {
	Name        string  `json:"name"`
	Loaded      bool    `json:"loaded"`
	Ack         zoneAck `json:"ack,omitempty"`
	SceneLevel  string  `json:"scene_level,omitempty"`
	SceneReason string  `json:"scene_reason,omitempty"`
	Error       string  `json:"error,omitempty"`
}

type deviceUpdateResult struct {
	PersistentFile bool             `json:"persistent_file"`
	Conflict       bool             `json:"conflict,omitempty"`
	Expected       zoneAck          `json:"expected"`
	Consumers      []consumerUpdate `json:"consumers"`
	Error          string           `json:"error,omitempty"`
	// failStatus is the status the proxy answers with when the write failed
	// for a reason other than a conflict (0 means 502). Not serialized.
	failStatus int
}

func (r deviceUpdateResult) complete() bool {
	if !r.PersistentFile || r.Error != "" || len(r.Consumers) != 2 {
		return false
	}
	for _, consumer := range r.Consumers {
		if !consumer.Loaded {
			return false
		}
	}
	return true
}

type zoneDeviceUpdater interface {
	Current(context.Context, config) ([]byte, zoneAck, error)
	Update(context.Context, config, []byte, zoneAck, zoneAck) deviceUpdateResult
	Status(context.Context, config, zoneAck) deviceUpdateResult
}

var errPersistentZoneConflict = errors.New("persistent ZoneSpec compare-and-swap conflict")

type zonePersistentStore interface {
	Read(context.Context, config) ([]byte, error)
	CompareAndSwap(context.Context, config, zoneAck, []byte, zoneAck) error
}

// fileZoneStore reads and replaces the zone file on this machine's
// filesystem (in the compose stack, the shared data volume).
type fileZoneStore struct{}

// zoneStoreError carries the status the proxy answers its own client with
// when a write fails for a reason other than a conflict. Zero means 502.
type zoneStoreError struct {
	status int
	msg    string
}

func (e *zoneStoreError) Error() string { return e.msg }

type liveZoneUpdater struct {
	client *http.Client
	store  zonePersistentStore
}

func newLiveZoneUpdater(cfg config) *liveZoneUpdater {
	return &liveZoneUpdater{
		client: &http.Client{Timeout: 8 * time.Second, CheckRedirect: noUpstreamRedirects},
		store:  fileZoneStore{},
	}
}

func (u *liveZoneUpdater) Current(ctx context.Context, cfg config) ([]byte, zoneAck, error) {
	body, err := u.store.Read(ctx, cfg)
	if err != nil {
		return nil, zoneAck{}, err
	}
	ack, err := zoneAckForBytes(body)
	if err != nil {
		return nil, zoneAck{}, fmt.Errorf("invalid persistent ZoneSpec: %w", err)
	}
	return body, ack, nil
}

func (u *liveZoneUpdater) Update(ctx context.Context, cfg config, specBytes []byte, base, expected zoneAck) deviceUpdateResult {
	result := deviceUpdateResult{Expected: expected}
	actualNext, err := zoneAckForBytes(specBytes)
	if err != nil || actualNext != expected || expected.Revision != base.Revision+1 {
		result.Error = "invalid ZoneSpec CAS transition"
		return result
	}
	if err := u.store.CompareAndSwap(ctx, cfg, base, specBytes, expected); err != nil {
		var storeErr *zoneStoreError
		switch {
		case errors.Is(err, errPersistentZoneConflict):
			result.Conflict = true
		case errors.As(err, &storeErr):
			result.failStatus = storeErr.status
		}
		result.Error = err.Error()
		return result
	}
	_, installed, err := u.Current(ctx, cfg)
	if err != nil {
		result.Error = err.Error()
		return result
	}
	if installed != expected {
		result.Error = fmt.Sprintf("persistent verification mismatch: got revision %d hash %s", installed.Revision, installed.ContentSHA256)
		return result
	}
	result.PersistentFile = true
	result.Consumers = []consumerUpdate{
		u.reloadConsumer(ctx, "detector", strings.TrimRight(cfg.detectorBase, "/")+"/api/zones", expected),
		u.reloadConsumer(ctx, "notifier", strings.TrimRight(cfg.notifierZonesBase, "/"), expected),
	}
	return result
}

func (u *liveZoneUpdater) Status(ctx context.Context, cfg config, expected zoneAck) deviceUpdateResult {
	result := deviceUpdateResult{
		Expected: expected,
		Consumers: []consumerUpdate{
			u.readConsumer(ctx, "detector", strings.TrimRight(cfg.detectorBase, "/")+"/api/zones/status", expected),
			u.readConsumer(ctx, "notifier", strings.TrimRight(cfg.notifierZonesBase, "/")+"/status", expected),
		},
	}
	_, actual, err := u.Current(ctx, cfg)
	if err != nil {
		result.Error = err.Error()
		return result
	}
	if actual != expected {
		result.Error = fmt.Sprintf("persistent ZoneSpec mismatch: revision %d hash %s", actual.Revision, actual.ContentSHA256)
		return result
	}
	result.PersistentFile = true
	return result
}

// errZoneEditingDisabled is returned when ZONE_SPEC_PATH is not set.
var errZoneEditingDisabled = &zoneStoreError{status: http.StatusServiceUnavailable, msg: "zone editing is not configured (ZONE_SPEC_PATH is empty)"}

func (fileZoneStore) Read(_ context.Context, cfg config) ([]byte, error) {
	if cfg.zoneSpecPath == "" {
		return nil, errZoneEditingDisabled
	}
	body, err := os.ReadFile(cfg.zoneSpecPath)
	if err != nil {
		return nil, fmt.Errorf("zone file read failed: %w", err)
	}
	return body, nil
}

func (fileZoneStore) CompareAndSwap(ctx context.Context, cfg config, base zoneAck, specBytes []byte, expected zoneAck) error {
	if cfg.zoneSpecPath == "" {
		return errZoneEditingDisabled
	}
	// The lock and the revision/hash comparison are performed in one shell
	// script before either the live file or its last-good backup changes.
	// This is the actual CAS boundary; the handler's earlier read is only the
	// user-facing conflict check.
	script, err := buildZoneSpecCASCommand(cfg.zoneSpecPath, base, expected)
	if err != nil {
		return err
	}
	cmd := exec.CommandContext(ctx, "sh", "-c", script)
	cmd.Stdin = bytes.NewReader(specBytes)
	out, err := cmd.CombinedOutput()
	if err != nil {
		message := truncate(string(out), 160)
		if strings.Contains(message, "ZONE_CAS_CONFLICT:") {
			return fmt.Errorf("%w: %s", errPersistentZoneConflict, message)
		}
		slog.Warn("zones: compare-and-swap failed", "err", err, "output", message)
		return fmt.Errorf("zone file update failed: %w: %s", err, message)
	}
	if bytes.Contains(out, []byte("ZONE_CAS_NOTICE:broke_dead_lock")) {
		slog.Warn("zones: compare-and-swap removed a lock whose holder had died", "path", cfg.zoneSpecPath)
	}
	return nil
}

// buildZoneSpecCASCommand returns the POSIX sh script fileZoneStore.CompareAndSwap
// runs. It reads the new bytes from stdin. Exit 73 with ZONE_CAS_CONFLICT:<why> on stderr is a conflict (the file
// is not the base, or another writer holds the lock); 74 is a payload that does
// not hash to expected; anything else is a failure.
//
// The lock is a directory next to the file (`mkdir .<name>.lock`) with an
// owner marker any writer that follows this protocol understands: the holder
// creates <lock>/owner.<pid>, holds an exclusive flock(2) on it,
// writes one line "<who> flock <pid> <epoch>" and renames it to <lock>/owner. It
// keeps the flock until it has removed the lock. The kernel drops the flock when
// the holder dies however it dies (SIGKILL, a container stop, a reboot), so
// a lock whose owner says "flock" is live exactly while its flock is held, across
// PID namespaces. A dead one is broken by whoever finds it: open the owner, take
// its flock without waiting, check the path still names that file, rename the
// lock directory away and delete it. A lock with no owner, or an owner that does
// not say "flock", is never broken by anyone.
//
// Under the lock the script checks the file is still the base, keeps the single
// last-good backup, and checks again (and that the lock is still its own)
// immediately before the rename. Its EXIT trap removes the lock only while the
// owner is its own file. The payload is read and hashed before the lock is
// taken, so a slow writer never holds the lock.
func buildZoneSpecCASCommand(zonePath string, base, expected zoneAck) (string, error) {
	if err := validateZoneSpecPath(zonePath); err != nil {
		return "", fmt.Errorf("invalid ZoneSpec path: %w", err)
	}
	if base.Revision <= 0 || !sha256RE.MatchString(base.ContentSHA256) ||
		expected.Revision != base.Revision+1 || !sha256RE.MatchString(expected.ContentSHA256) {
		return "", fmt.Errorf("invalid persistent CAS metadata")
	}
	zoneDir := filepath.Dir(zonePath)
	lockPath := filepath.Join(zoneDir, "."+filepath.Base(zonePath)+".lock")
	return `set -eu
umask 022
zone_path=` + shellQuote(zonePath) + `; zone_dir=` + shellQuote(zoneDir) + `; lock=` + shellQuote(lockPath) + `
base_hash=` + strings.ToLower(base.ContentSHA256) + `; base_revision="` + strconv.Itoa(base.Revision) + `"
next_hash=` + strings.ToLower(expected.ContentSHA256) + `
tmp=""; bak_tmp=""; marker="$lock/owner.$$"; dead="${lock}.dead.$$"; held=0
release() {
  rm -f ${tmp:+"$tmp"} ${bak_tmp:+"$bak_tmp"}
  [ "$held" = 1 ] || return 0
  if [ "$lock/owner" -ef /proc/self/fd/9 ] || { [ ! -e "$lock/owner" ] && [ -e "$marker" ]; }; then
    rm -f "$lock/owner" "$marker"; rmdir "$lock" 2>/dev/null || true
  fi
}
trap release EXIT
trap 'exit 75' HUP INT TERM
conflict() { echo "ZONE_CAS_CONFLICT:$1" >&2; exit 73; }
is_base() {
  [ "$(sha256sum "$1" | awk '{print $1}')" = "$base_hash" ] &&
  [ "$(sed -n 's/.*"revision"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$1" | head -n 1)" = "$base_revision" ]
}
take_lock() {
  mkdir -m 0775 "$lock" 2>/dev/null || return 1
  held=1
  { exec 9>"$marker" && flock -n 9 && printf 'dashboard flock %s %s\n' "$$" "$(date +%s)" >&9 &&
    mv -f "$marker" "$lock/owner"; } || { echo ZONE_CAS_LOCK_FAILED >&2; exit 70; }
}
break_dead_lock() {
  ( exec 8<"$lock/owner" || exit 1
    read -r _ liveness _ <&8 || exit 1
    [ "$liveness" = flock ] || exit 1
    flock -n 8 || exit 1
    [ "$lock/owner" -ef /proc/self/fd/8 ] || exit 1
    rm -rf "$dead"; mv "$lock" "$dead" || exit 1
  ) 2>/dev/null || return 1
  rm -rf "$dead"
  echo ZONE_CAS_NOTICE:broke_dead_lock >&2
}
mkdir -p "$zone_dir"
[ -f "$zone_path" ] || conflict missing
tmp=$(mktemp "${zone_path}.tmp.XXXXXX"); bak_tmp=$(mktemp "${zone_path}.bak.XXXXXX")
cat >"$tmp"; chmod 0644 "$tmp"
if [ "$(sha256sum "$tmp" | awk '{print $1}')" != "$next_hash" ]; then echo ZONE_CAS_PAYLOAD_MISMATCH >&2; exit 74; fi
take_lock || { break_dead_lock && take_lock; } || conflict locked
rm -rf "$lock".dead.*
[ -f "$zone_path" ] || conflict missing
is_base "$zone_path" || conflict stale
cp -p "$zone_path" "$bak_tmp"; is_base "$bak_tmp" || conflict stale
mv -f "$bak_tmp" "${zone_path}.bak"
[ "$lock/owner" -ef /proc/self/fd/9 ] || conflict lost_lock
is_base "$zone_path" || conflict stale
mv -f "$tmp" "$zone_path"
sync`, nil
}

func shellQuote(value string) string {
	return "'" + strings.ReplaceAll(value, "'", "'\"'\"'") + "'"
}

func zoneAckForBytes(body []byte) (zoneAck, error) {
	var fields struct {
		Schema   string `json:"schema"`
		Revision int    `json:"revision"`
		CameraID string `json:"camera_id"`
	}
	if err := json.Unmarshal(body, &fields); err != nil {
		return zoneAck{}, err
	}
	if fields.Schema != zoneSpecSchema || fields.Revision <= 0 || fields.CameraID == "" {
		return zoneAck{}, fmt.Errorf("invalid schema/revision/camera_id")
	}
	return zoneAck{
		Schema: fields.Schema, Revision: fields.Revision, CameraID: fields.CameraID,
		ContentSHA256: fmt.Sprintf("%x", sha256.Sum256(body)),
	}, nil
}

func (u *liveZoneUpdater) reloadConsumer(ctx context.Context, name, base string, expected zoneAck) consumerUpdate {
	if base == "" {
		return consumerUpdate{Name: name, Error: "zones API not configured"}
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, base+"/reload", nil)
	if err != nil {
		return consumerUpdate{Name: name, Error: err.Error()}
	}
	resp, err := u.client.Do(req)
	if err != nil {
		// The client error names the internal address; log it, return less.
		slog.Warn("zone consumer unreachable", "consumer", name, "err", err)
		return consumerUpdate{Name: name, Error: name + " unreachable"}
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode != http.StatusOK {
		return consumerUpdate{Name: name, Error: fmt.Sprintf("reload status %d: %s", resp.StatusCode, truncate(string(body), 160))}
	}
	return decodeConsumerAck(name, body, expected)
}

func (u *liveZoneUpdater) readConsumer(ctx context.Context, name, endpoint string, expected zoneAck) consumerUpdate {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return consumerUpdate{Name: name, Error: err.Error()}
	}
	resp, err := u.client.Do(req)
	if err != nil {
		// The client error names the internal address; log it, return less.
		slog.Warn("zone consumer unreachable", "consumer", name, "err", err)
		return consumerUpdate{Name: name, Error: name + " unreachable"}
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if resp.StatusCode != http.StatusOK {
		return consumerUpdate{Name: name, Error: fmt.Sprintf("status %d", resp.StatusCode)}
	}
	return decodeConsumerAck(name, body, expected)
}

func decodeConsumerAck(name string, body []byte, expected zoneAck) consumerUpdate {
	// Detector returns scene validity directly; notifier nests it beside the
	// notifier's own ZoneSpec acknowledgement.
	var envelope struct {
		ZoneSpec zoneAck `json:"zone_spec"`
		Level    string  `json:"level"`
		Reason   string  `json:"reason"`
		Scene    *struct {
			Level  string `json:"level"`
			Reason string `json:"reason"`
		} `json:"scene_validity"`
	}
	if err := json.Unmarshal(body, &envelope); err != nil {
		return consumerUpdate{Name: name, Error: "invalid ack JSON: " + err.Error()}
	}
	ack := envelope.ZoneSpec
	loaded := ack == expected
	level, reason := envelope.Level, envelope.Reason
	if envelope.Scene != nil {
		level, reason = envelope.Scene.Level, envelope.Scene.Reason
	}
	result := consumerUpdate{
		Name: name, Loaded: loaded, Ack: ack,
		SceneLevel: level, SceneReason: reason,
	}
	if !loaded {
		result.Error = "ack does not match expected revision/hash"
	}
	return result
}

func truncate(s string, max int) string {
	s = strings.TrimSpace(s)
	if len(s) > max {
		return s[:max]
	}
	return s
}
