package main

import (
	"bytes"
	"context"
	"log/slog"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

// shadow_spec_info.json carries the additive fields the Swift StatusReport
// writes, including registrar.spec; the older fixtures have no registrar
// object, which is how a pre-StatusReport registrar looks.

// nudgeHarness is a zone file in a temp dir, the live snapshot, and a nudger
// whose reload is the poll's own reloadZonesOnce, counted.
type nudgeHarness struct {
	t       *testing.T
	path    string
	cfg     config
	zones   atomic.Pointer[loadedZones]
	reloads atomic.Int64
	logBuf  *syncBuffer
	metrics *notifierMetrics
	nudger  *zoneReloadNudger
}

type syncBuffer struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *syncBuffer) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *syncBuffer) count(sub string) int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return strings.Count(s.b.String(), sub)
}

func newNudgeHarness(t *testing.T, revision int, before func()) *nudgeHarness {
	t.Helper()
	h := &nudgeHarness{t: t, path: filepath.Join(t.TempDir(), "zones.json"), logBuf: &syncBuffer{}, metrics: &notifierMetrics{}}
	h.cfg = config{ZonesPath: h.path}
	h.writeZones(revision)
	z, err := readZones(h.path)
	if err != nil {
		t.Fatal(err)
	}
	h.zones.Store(z)
	log := slog.New(slog.NewTextHandler(h.logBuf, nil))
	h.nudger = newZoneReloadNudger(log, h.metrics, h.zones.Load, func() reloadOutcome {
		h.reloads.Add(1)
		if before != nil {
			before()
		}
		return reloadZonesOnce(log, h.cfg, &h.zones)
	})
	return h
}

// writeZones replaces the file the way the registrar does: temp + rename, so a
// concurrent reader never sees a half-written file.
func (h *nudgeHarness) writeZones(revision int) {
	h.t.Helper()
	tmp := h.path + ".tmp"
	minimalZonesJSON(h.t, tmp, float64(revision), "", revision)
	if err := os.Rename(tmp, h.path); err != nil {
		h.t.Fatal(err)
	}
}

func (h *nudgeHarness) fileHash() string {
	h.t.Helper()
	z, err := readZones(h.path)
	if err != nil {
		h.t.Fatal(err)
	}
	return z.contentHash
}

// drain runs every queued reload on the calling goroutine, without the
// re-check timer, so decision tests are deterministic.
func (h *nudgeHarness) drain() {
	for {
		select {
		case <-h.nudger.signal:
			h.nudger.attempt()
		default:
			return
		}
	}
}

func (h *nudgeHarness) waitFor(cond func() bool) {
	h.t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for !cond() {
		if time.Now().After(deadline) {
			h.t.Fatal("condition not met within 5s")
		}
		time.Sleep(2 * time.Millisecond)
	}
}

func TestRegistrationSpecTarget(t *testing.T) {
	rev := func(v int) *int { return &v }
	tests := []struct {
		name   string
		doc    *registrationDocument
		want   zoneSpecTarget
		wantOK bool
	}{
		{name: "nil document", doc: nil},
		{name: "no revision anywhere", doc: &registrationDocument{}},
		{name: "top-level revision only (older registrar)", doc: &registrationDocument{Revision: rev(49)}, want: zoneSpecTarget{revision: 49}, wantOK: true},
		{name: "non-positive top-level revision", doc: &registrationDocument{Revision: rev(0)}},
		{
			name:   "registrar.spec wins over top-level",
			doc:    &registrationDocument{Revision: rev(49), Registrar: &registrationRegistrar{Spec: &registrationSpecInfo{Revision: 50, FileSHA256: "ABCDEF"}}},
			want:   zoneSpecTarget{revision: 50, fileSHA256: "abcdef"},
			wantOK: true,
		},
		{
			name:   "registrar without spec (spec_error) falls back",
			doc:    &registrationDocument{Revision: rev(49), Registrar: &registrationRegistrar{}},
			want:   zoneSpecTarget{revision: 49},
			wantOK: true,
		},
		{
			name:   "empty spec object falls back",
			doc:    &registrationDocument{Revision: rev(49), Registrar: &registrationRegistrar{Spec: &registrationSpecInfo{}}},
			want:   zoneSpecTarget{revision: 49},
			wantOK: true,
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			got, ok := registrationSpecTarget(tc.doc)
			if ok != tc.wantOK || got != tc.want {
				t.Fatalf("got %+v,%v want %+v,%v", got, ok, tc.want, tc.wantOK)
			}
		})
	}
}

func TestRegistrationSpecTargetFromFixtures(t *testing.T) {
	tests := []struct {
		fixture string
		want    zoneSpecTarget
	}{
		{fixture: "shadow_spec_info.json", want: zoneSpecTarget{revision: 52, fileSHA256: strings.Repeat("0", 64)}},
		{fixture: "shadow_dry_run.json", want: zoneSpecTarget{revision: 49}},
		{fixture: "active_fixed_closed.json", want: zoneSpecTarget{revision: 50}},
	}
	for _, tc := range tests {
		t.Run(tc.fixture, func(t *testing.T) {
			doc, err := decodeRegistrationDocument(registrationFixture(t, tc.fixture))
			if err != nil {
				t.Fatal(err)
			}
			got, ok := registrationSpecTarget(doc)
			if !ok || got != tc.want {
				t.Fatalf("got %+v,%v want %+v", got, ok, tc.want)
			}
		})
	}
}

// TestZoneNudgerDecisions drives nudge + a synchronous drain. Each case starts
// from a loaded revision 5 file.
func TestZoneNudgerDecisions(t *testing.T) {
	tests := []struct {
		name        string
		run         func(h *nudgeHarness)
		wantReloads int64
		wantRev     int
		wantNudged  int // zones_reload_nudged log lines
	}{
		{
			name: "new revision reloads once",
			run: func(h *nudgeHarness) {
				h.writeZones(6)
				h.nudger.nudge(zoneSpecTarget{revision: 6})
				h.drain()
			},
			wantReloads: 1, wantRev: 6, wantNudged: 1,
		},
		{
			name: "new revision with matching hash reloads once",
			run: func(h *nudgeHarness) {
				h.writeZones(6)
				h.nudger.nudge(zoneSpecTarget{revision: 6, fileSHA256: h.fileHash()})
				h.drain()
			},
			wantReloads: 1, wantRev: 6, wantNudged: 1,
		},
		{
			name: "same revision repeated N times reloads once",
			run: func(h *nudgeHarness) {
				h.writeZones(6)
				target := zoneSpecTarget{revision: 6, fileSHA256: h.fileHash()}
				for range 20 {
					h.nudger.nudge(target)
					h.drain()
				}
			},
			wantReloads: 1, wantRev: 6, wantNudged: 1,
		},
		{
			name: "target already loaded never reloads",
			run: func(h *nudgeHarness) {
				for range 20 {
					h.nudger.nudge(zoneSpecTarget{revision: 5, fileSHA256: h.fileHash()})
					h.nudger.nudge(zoneSpecTarget{revision: 5})
					h.drain()
				}
			},
			wantReloads: 0, wantRev: 5,
		},
		{
			name: "file not yet matching: repeated same target does not retry",
			run: func(h *nudgeHarness) {
				for range 10 {
					h.nudger.nudge(zoneSpecTarget{revision: 6})
					h.drain()
				}
			},
			wantReloads: 1, wantRev: 5,
		},
		{
			name: "hash differs with same revision reloads",
			run: func(h *nudgeHarness) {
				h.nudger.nudge(zoneSpecTarget{revision: 5, fileSHA256: strings.Repeat("f", 64)})
				h.drain()
			},
			wantReloads: 1, wantRev: 5,
		},
		{
			name: "older revision is ignored",
			run: func(h *nudgeHarness) {
				h.nudger.nudge(zoneSpecTarget{revision: 4, fileSHA256: strings.Repeat("f", 64)})
				h.nudger.nudge(zoneSpecTarget{revision: 4})
				h.drain()
			},
			wantReloads: 0, wantRev: 5,
		},
		{
			name: "queued burst coalesces into one reload of the newest file",
			run: func(h *nudgeHarness) {
				for r := 6; r <= 30; r++ {
					h.writeZones(r)
					h.nudger.nudge(zoneSpecTarget{revision: r})
				}
				h.drain()
			},
			wantReloads: 1, wantRev: 30, wantNudged: 1,
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			h := newNudgeHarness(t, 5, nil)
			tc.run(h)
			if got := h.reloads.Load(); got != tc.wantReloads {
				t.Fatalf("reloads = %d, want %d", got, tc.wantReloads)
			}
			if got := h.zones.Load().revision; got != tc.wantRev {
				t.Fatalf("loaded revision = %d, want %d", got, tc.wantRev)
			}
			if got := h.logBuf.count("zones_reload_nudged"); got != tc.wantNudged {
				t.Fatalf("zones_reload_nudged lines = %d, want %d", got, tc.wantNudged)
			}
		})
	}
}

func TestZoneNudgerNilIsNoop(t *testing.T) {
	var n *zoneReloadNudger
	n.nudge(zoneSpecTarget{revision: 1}) // must not panic
}

// TestRegistrationMonitorNudgesZoneReload goes through handle(): documents
// with and without registrar.spec, shadow mode, and one with no revision.
func TestRegistrationMonitorNudgesZoneReload(t *testing.T) {
	tests := []struct {
		name        string
		payload     func(t *testing.T, h *nudgeHarness) []byte
		wantReloads int64
		wantRev     int
	}{
		{
			name: "shadow document without registrar.spec uses top-level revision",
			payload: func(t *testing.T, h *nudgeHarness) []byte {
				h.writeZones(49)
				return registrationFixture(t, "shadow_dry_run.json")
			},
			wantReloads: 1, wantRev: 49,
		},
		{
			name: "registrar.spec with the file's hash",
			payload: func(t *testing.T, h *nudgeHarness) []byte {
				h.writeZones(52)
				p := registrationFixture(t, "shadow_spec_info.json")
				return bytes.Replace(p, []byte(strings.Repeat("0", 64)), []byte(h.fileHash()), 1)
			},
			wantReloads: 1, wantRev: 52,
		},
		{
			name: "document without any revision",
			payload: func(*testing.T, *nudgeHarness) []byte {
				return []byte(`{"running":false,"mode":"shadow"}`)
			},
			wantReloads: 0, wantRev: 5,
		},
		{
			name: "malformed document",
			payload: func(*testing.T, *nudgeHarness) []byte {
				return []byte(`not json`)
			},
			wantReloads: 0, wantRev: 5,
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			h := newNudgeHarness(t, 5, nil)
			m := newRegistrationMonitor(testLogger(), "sev/test/state/registration", registrationMonitorOptions{subscribed: true}, &notifierMetrics{}, nil, nil)
			m.zoneNudger = h.nudger
			payload := tc.payload(t, h)
			for range 3 { // retained redelivery
				m.handle(payload)
				h.drain()
			}
			if got := h.reloads.Load(); got != tc.wantReloads {
				t.Fatalf("reloads = %d, want %d", got, tc.wantReloads)
			}
			if got := h.zones.Load().revision; got != tc.wantRev {
				t.Fatalf("loaded revision = %d, want %d", got, tc.wantRev)
			}
		})
	}
}

// TestZoneNudgerBurstWithSlowReload runs the real loop: many different
// revisions arrive while a slow reload is in flight. Reloads stay bounded and
// the newest file ends up loaded.
func TestZoneNudgerBurstWithSlowReload(t *testing.T) {
	h := newNudgeHarness(t, 5, func() { time.Sleep(30 * time.Millisecond) })
	h.nudger.recheckDelay = 10 * time.Millisecond
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go h.nudger.run(ctx)

	const last = 105
	for r := 6; r <= last; r++ {
		h.writeZones(r)
		h.nudger.nudge(zoneSpecTarget{revision: r})
	}
	want := h.fileHash()
	h.waitFor(func() bool { return h.zones.Load().contentHash == want })
	time.Sleep(100 * time.Millisecond) // let any re-check settle
	if got := h.reloads.Load(); got > 5 {
		t.Fatalf("reloads = %d for %d nudges, want <= 5", got, last-5)
	}
	if got := h.zones.Load().revision; got != last {
		t.Fatalf("loaded revision = %d, want %d", got, last)
	}
}

// TestZoneNudgerRecheck covers the registrar publishing before its rename: one
// short re-check, then nothing more (the poll takes over).
func TestZoneNudgerRecheck(t *testing.T) {
	tests := []struct {
		name        string
		renameAfter bool // write the file after the first reload
		wantReloads int64
		wantRev     int
	}{
		{name: "file lands before the re-check", renameAfter: true, wantReloads: 2, wantRev: 6},
		{name: "file never lands: exactly one re-check", renameAfter: false, wantReloads: 2, wantRev: 5},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			first := make(chan struct{})
			var once sync.Once
			var h *nudgeHarness
			h = newNudgeHarness(t, 5, func() {
				once.Do(func() { close(first) })
			})
			h.nudger.recheckDelay = 50 * time.Millisecond
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			go h.nudger.run(ctx)

			h.nudger.nudge(zoneSpecTarget{revision: 6})
			<-first
			if tc.renameAfter {
				h.writeZones(6)
			}
			h.waitFor(func() bool { return h.reloads.Load() >= tc.wantReloads })
			time.Sleep(300 * time.Millisecond) // no further reloads
			if got := h.reloads.Load(); got != tc.wantReloads {
				t.Fatalf("reloads = %d, want %d", got, tc.wantReloads)
			}
			if got := h.zones.Load().revision; got != tc.wantRev {
				t.Fatalf("loaded revision = %d, want %d", got, tc.wantRev)
			}
		})
	}
}

// TestRegistrationCallbackPromptDuringSlowReload: while a reload is blocked,
// the MQTT callback (offer) and the monitor's handle both return at once.
func TestRegistrationCallbackPromptDuringSlowReload(t *testing.T) {
	release := make(chan struct{})
	started := make(chan struct{}, 16)
	h := newNudgeHarness(t, 5, func() {
		started <- struct{}{}
		<-release
	})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	go h.nudger.run(ctx)
	defer close(release)

	m := newRegistrationMonitor(testLogger(), "sev/test/state/registration", registrationMonitorOptions{subscribed: true}, &notifierMetrics{}, nil, nil)
	m.zoneNudger = h.nudger

	m.handle([]byte(`{"revision":6}`))
	select {
	case <-started:
	case <-time.After(5 * time.Second):
		t.Fatal("reload never started")
	}

	begin := time.Now()
	for r := 7; r < 107; r++ {
		payload := []byte(`{"mode":"shadow","revision":` + strconv.Itoa(r) + `}`)
		m.offer(payload)
		m.handle(payload)
	}
	if elapsed := time.Since(begin); elapsed > time.Second {
		t.Fatalf("100 deliveries took %v while a reload was blocked", elapsed)
	}
}

func TestZoneNudgeMetrics(t *testing.T) {
	h := newNudgeHarness(t, 5, nil)
	h.writeZones(6)
	h.nudger.nudge(zoneSpecTarget{revision: 6})
	h.drain()
	h.nudger.nudge(zoneSpecTarget{revision: 7}) // file still 6: unchanged
	h.drain()

	var out bytes.Buffer
	writeRegistrationMetrics(&out, h.metrics, time.Now())
	for _, want := range []string{
		`sev_notifier_registration_zone_reload_nudges_total{outcome="applied"} 1`,
		`sev_notifier_registration_zone_reload_nudges_total{outcome="unchanged"} 1`,
		`sev_notifier_registration_zone_reload_nudges_total{outcome="error"} 0`,
	} {
		if !strings.Contains(out.String(), want) {
			t.Fatalf("metrics missing %q\n%s", want, out.String())
		}
	}
	var none bytes.Buffer
	writeRegistrationMetrics(&none, nil, time.Now())
	if !strings.Contains(none.String(), `registration_zone_reload_nudges_total{outcome="applied"} 0`) {
		t.Fatal("nil metrics must still render the nudge series")
	}
}

func TestZoneNudgeOutcomeIndex(t *testing.T) {
	tests := []struct {
		in   reloadOutcome
		want int
	}{
		{reloadApplied, zoneNudgeApplied},
		{reloadNoContentChange, zoneNudgeUnchanged},
		{reloadError, zoneNudgeError},
	}
	for _, tc := range tests {
		if got := zoneNudgeOutcomeIndex(tc.in); got != tc.want {
			t.Fatalf("zoneNudgeOutcomeIndex(%d) = %d, want %d", tc.in, got, tc.want)
		}
	}
}

func TestSecretPresence(t *testing.T) {
	tests := []struct {
		name, in, want string
	}{
		{name: "unset", in: "", want: "unset"},
		{name: "set", in: "my-secret-topic", want: "set(len=15)"},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			got := secretPresence(tc.in)
			if got != tc.want {
				t.Fatalf("secretPresence(%q) = %q, want %q", tc.in, got, tc.want)
			}
			if tc.in != "" && strings.Contains(got, tc.in) {
				t.Fatal("secret value leaked")
			}
		})
	}
}
