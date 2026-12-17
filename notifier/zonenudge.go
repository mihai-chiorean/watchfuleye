// zonenudge.go — reload the zone spec as soon as the scene registrar reports a
// new one.
//
// The registrar is the single writer of ZONES_PATH. Its retained status
// document on <MQTT_TOPIC_PREFIX>/state/registration names the spec it sees:
// registrar.spec.{revision,file_sha256}, or only the top-level revision on an
// older registrar. When that differs from the loaded spec, the notifier runs
// the same reload the 30 s poll runs (reloadZonesForScene). The message is only
// a nudge: the file on disk stays the source of truth, and the poll stays as the
// fallback.
//
// Safety:
//   - nudge never does I/O and never blocks: it compares against the in-memory
//     snapshot and sends on a 1-slot channel. It runs on the registration
//     monitor's goroutine, which the MQTT callback already only feeds.
//   - repeats are dropped: a target already nudged (retained redelivery on
//     reconnect, the registrar republishing the same revision) is ignored, and
//     a burst collapses into the single pending slot.
//   - if the file does not match the target after the reload (the registrar
//     published just before its rename), one re-check runs after
//     zoneNudgeRecheckDelay. Anything later is left to the poll.
package main

import (
	"context"
	"log/slog"
	"strings"
	"sync"
	"time"
)

// zoneNudgeRecheckDelay is the wait before the single re-check. The registrar
// publishes within moments of its rename, so a couple of seconds covers the
// publish-before-rename order; the 30 s poll covers anything slower.
const zoneNudgeRecheckDelay = 2 * time.Second

// Nudge outcomes, a fixed set so the metric has bounded cardinality.
const (
	zoneNudgeApplied = iota
	zoneNudgeUnchanged
	zoneNudgeError
	zoneNudgeOutcomeCount
)

var zoneNudgeOutcomeNames = [zoneNudgeOutcomeCount]string{"applied", "unchanged", "error"}

func zoneNudgeOutcomeIndex(o reloadOutcome) int {
	switch o {
	case reloadApplied:
		return zoneNudgeApplied
	case reloadNoContentChange:
		return zoneNudgeUnchanged
	default:
		return zoneNudgeError
	}
}

// zoneSpecTarget is the spec the registrar reports. fileSHA256 is the
// exact-byte SHA-256 of the file, the same value as loadedZones.contentHash;
// it is empty when the document carries only the top-level revision.
type zoneSpecTarget struct {
	revision   int
	fileSHA256 string
}

// registrationSpecTarget extracts the reported spec: registrar.spec when it is
// present, otherwise the top-level revision. ok is false when neither is.
func registrationSpecTarget(doc *registrationDocument) (zoneSpecTarget, bool) {
	if doc == nil {
		return zoneSpecTarget{}, false
	}
	if r := doc.Registrar; r != nil && r.Spec != nil && (r.Spec.Revision > 0 || r.Spec.FileSHA256 != "") {
		return zoneSpecTarget{revision: r.Spec.Revision, fileSHA256: strings.ToLower(r.Spec.FileSHA256)}, true
	}
	if doc.Revision != nil && *doc.Revision > 0 {
		return zoneSpecTarget{revision: *doc.Revision}, true
	}
	return zoneSpecTarget{}, false
}

// satisfiedBy reports whether the loaded spec already is (or is newer than)
// the target, so no reload is needed.
func (t zoneSpecTarget) satisfiedBy(cur *loadedZones) bool {
	if cur == nil {
		return false
	}
	if t.revision > 0 && t.revision < cur.revision {
		return true // an older document: the file reload would be rejected anyway
	}
	if t.fileSHA256 != "" {
		return t.fileSHA256 == strings.ToLower(cur.contentHash)
	}
	return t.revision <= cur.revision
}

type zoneReloadNudger struct {
	log          *slog.Logger
	metrics      *notifierMetrics
	reload       func() reloadOutcome
	loaded       func() *loadedZones
	recheckDelay time.Duration

	signal chan struct{}

	mu      sync.Mutex
	last    zoneSpecTarget
	hasLast bool
	pending zoneSpecTarget
}

func newZoneReloadNudger(log *slog.Logger, metrics *notifierMetrics, loaded func() *loadedZones, reload func() reloadOutcome) *zoneReloadNudger {
	return &zoneReloadNudger{
		log: log, metrics: metrics, reload: reload, loaded: loaded,
		recheckDelay: zoneNudgeRecheckDelay,
		signal:       make(chan struct{}, 1),
	}
}

// nudge asks for a reload when the target differs from the loaded spec. It
// never blocks and never touches the filesystem.
func (n *zoneReloadNudger) nudge(t zoneSpecTarget) {
	if n == nil || t.satisfiedBy(n.loaded()) {
		return
	}
	n.mu.Lock()
	if n.hasLast && n.last == t {
		n.mu.Unlock()
		return
	}
	n.last, n.hasLast, n.pending = t, true, t
	n.mu.Unlock()
	select {
	case n.signal <- struct{}{}:
	default: // a reload is already queued; it will read the latest file
	}
}

func (n *zoneReloadNudger) run(ctx context.Context) {
	recheck := time.NewTimer(time.Hour)
	recheck.Stop()
	defer recheck.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-n.signal:
			if n.attempt() {
				recheck.Reset(n.recheckDelay)
			} else {
				recheck.Stop()
			}
		case <-recheck.C:
			n.attempt()
		}
	}
}

// attempt runs one reload and reports whether the loaded spec still falls
// short of the newest target.
func (n *zoneReloadNudger) attempt() bool {
	n.mu.Lock()
	target := n.pending
	n.mu.Unlock()
	outcome := n.reload()
	if n.metrics != nil {
		n.metrics.registrationZoneNudges[zoneNudgeOutcomeIndex(outcome)].Add(1)
	}
	cur := n.loaded()
	if outcome == reloadApplied && cur != nil {
		n.log.Info("zones_reload_nudged",
			"revision", cur.revision,
			"content_sha256", cur.contentHash,
			"target_revision", target.revision,
			"target_file_sha256", target.fileSHA256,
		)
	}
	return !target.satisfiedBy(cur)
}
