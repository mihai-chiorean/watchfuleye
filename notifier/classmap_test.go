package main

import (
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/mihai-chiorean/dwellfsm"
	observationclassifier "github.com/mihai-chiorean/watchfuleye/notifier/observation"
)

// The first eight COCO classes are enough for every role; the tail only has
// to make the file 80 lines long.
func cocoLabels() []string {
	labels := []string{"person", "bicycle", "car", "motorcycle", "airplane", "bus", "train", "truck"}
	for len(labels) < 80 {
		labels = append(labels, "coco_"+string(rune('a'+len(labels)%26))+string(rune('a'+len(labels)/26)))
	}
	return labels
}

var defaultLabels = []string{
	"covered_motorcycle", "uncovered_motorcycle", "garbage_bin", "person", "bicycle",
	"car", "fire_hydrant", "truck", "bus", "dog", "cat",
}

func envMap(env map[string]string) func(string) string {
	return func(key string) string { return env[key] }
}

func TestResolveClassMapping(t *testing.T) {
	legacy := classMapping{Person: 3, CoveredMotorcycle: 0, UncoveredMotorcycle: 1, Occluders: []int{3, 4, 5, 7, 8}}
	coco := classMapping{Person: 0, CoveredMotorcycle: classNone, UncoveredMotorcycle: 3, Occluders: []int{0, 1, 2, 7, 5}}

	cases := []struct {
		name    string
		env     map[string]string
		labels  []string
		want    classMapping
		wantErr string // substring of the error; empty means success
	}{
		{name: "no settings, no label file: the default ids", want: legacy},
		{name: "no settings, default label file: the default ids", labels: defaultLabels, want: legacy},
		{
			name: "default label file, explicit names", labels: defaultLabels,
			env: map[string]string{
				envClassPerson: "person", envClassCoveredBike: "covered_motorcycle",
				envClassUncoveredBike: "uncovered_motorcycle", envClassOccluders: "person, bicycle,car,truck,bus",
			},
			want: legacy,
		},
		{
			name: "COCO by name", labels: cocoLabels(),
			env:  map[string]string{envClassCoveredBike: "none", envClassUncoveredBike: "motorcycle"},
			want: coco,
		},
		{
			name: "COCO by id, no label file",
			env: map[string]string{
				envClassPerson: "0", envClassCoveredBike: "none", envClassUncoveredBike: "3",
				envClassOccluders: "0,1,2,7,5",
			},
			want: coco,
		},
		{
			name: "ids and names mix", labels: cocoLabels(),
			env: map[string]string{
				envClassPerson: " 0 ", envClassCoveredBike: "none", envClassUncoveredBike: "motorcycle",
				envClassOccluders: "person,2",
			},
			want: classMapping{Person: 0, CoveredMotorcycle: classNone, UncoveredMotorcycle: 3, Occluders: []int{0, 2}},
		},
		{
			name: "only a covered class", labels: defaultLabels,
			env:  map[string]string{envClassUncoveredBike: "none"},
			want: classMapping{Person: 3, CoveredMotorcycle: 0, UncoveredMotorcycle: classNone, Occluders: []int{3, 4, 5, 7, 8}},
		},

		{
			name: "COCO label file with no settings: the default names are missing", labels: cocoLabels(),
			wantErr: `CLASS_COVERED_MOTORCYCLE default "covered_motorcycle": no such name`,
		},
		{
			name: "unknown name", labels: defaultLabels,
			env:     map[string]string{envClassPerson: "pedestrian"},
			wantErr: "CLASS_PERSON=pedestrian: no such name",
		},
		{
			name:    "name without a label file",
			env:     map[string]string{envClassPerson: "person"},
			wantErr: "CLASS_PERSON=person: a label name needs LABELS_PATH",
		},
		{
			name: "id out of range", labels: defaultLabels,
			env:     map[string]string{envClassPerson: "11"},
			wantErr: "CLASS_PERSON=11: class id out of range, the label file has 11 classes (0-10)",
		},
		{
			name:    "negative id",
			env:     map[string]string{envClassPerson: "-1"},
			wantErr: "CLASS_PERSON=-1: a class id cannot be negative",
		},
		{
			name:    "person cannot be none",
			env:     map[string]string{envClassPerson: "none"},
			wantErr: "CLASS_PERSON=none: this class is required",
		},
		{
			name:    "person shares an id with a motorcycle",
			env:     map[string]string{envClassPerson: "1"},
			wantErr: "CLASS_PERSON resolves to class id 1, which is also a motorcycle class",
		},
		{
			name:    "both motorcycle roles on one id",
			env:     map[string]string{envClassCoveredBike: "1"},
			wantErr: "CLASS_COVERED_MOTORCYCLE and CLASS_UNCOVERED_MOTORCYCLE both resolve to class id 1",
		},
		{
			name:    "no motorcycle class at all",
			env:     map[string]string{envClassCoveredBike: "none", envClassUncoveredBike: "none"},
			wantErr: "at least one motorcycle class is required",
		},
		{
			// COCO ids for the alert roles with the occluder list left at the
			// default ids: 3 is the motorcycle there.
			name:    "default occluder ids collide with a remapped motorcycle",
			env:     map[string]string{envClassPerson: "0", envClassCoveredBike: "none", envClassUncoveredBike: "3"},
			wantErr: "CLASS_OCCLUDERS default 3,4,5,7,8 contains class id 3, which is a motorcycle class",
		},
		{
			name: "occluder name missing from the label file", labels: defaultLabels,
			env:     map[string]string{envClassOccluders: "person,van"},
			wantErr: "CLASS_OCCLUDERS=person,van: CLASS_OCCLUDERS=van: no such name",
		},
		{
			name:    "occluder listed twice",
			env:     map[string]string{envClassOccluders: "3,4,3"},
			wantErr: "lists class id 3 more than once",
		},
		{
			name:    "empty occluder entry",
			env:     map[string]string{envClassOccluders: "3,,4"},
			wantErr: "CLASS_OCCLUDERS=3,,4 has an empty entry",
		},
		{
			name:    "occluders cannot be none",
			env:     map[string]string{envClassOccluders: "none"},
			wantErr: "CLASS_OCCLUDERS=none: this class is required",
		},
		{
			name: "duplicate label name", labels: []string{"person", "motorcycle", "motorcycle"},
			env:     map[string]string{envClassCoveredBike: "none", envClassUncoveredBike: "motorcycle", envClassOccluders: "person"},
			wantErr: "the label file has this name at class ids 1 and 2",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, err := resolveClassMapping(envMap(tc.env), tc.labels)
			if tc.wantErr != "" {
				if err == nil {
					t.Fatalf("got %+v, want an error containing %q", got, tc.wantErr)
				}
				if !strings.Contains(err.Error(), tc.wantErr) {
					t.Fatalf("error %q does not contain %q", err, tc.wantErr)
				}
				return
			}
			if err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if !reflect.DeepEqual(got, tc.want) {
				t.Fatalf("got %+v, want %+v", got, tc.want)
			}
		})
	}
}

// The mapping with nothing configured is the one the notifier always had.
func TestDefaultClassMappingIsUnchanged(t *testing.T) {
	want := classMapping{Person: 3, CoveredMotorcycle: 0, UncoveredMotorcycle: 1, Occluders: []int{3, 4, 5, 7, 8}}
	if got := defaultClassMapping(); !reflect.DeepEqual(got, want) {
		t.Fatalf("defaultClassMapping()=%+v, want %+v", got, want)
	}
	got, err := loadClassMapping(envMap(nil))
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("loadClassMapping with an empty environment=%+v, want %+v", got, want)
	}
	if (config{}).classes().Person != 3 {
		t.Fatal("a zero config must use the default mapping")
	}
	if a, b := observationclassifier.ConfigSHA256(got.observationConfig()), observationclassifier.ConfigSHA256(observationclassifier.DefaultConfig()); a != b {
		t.Fatalf("default observation config digest changed: %s != %s", a, b)
	}
}

// The label file shipped with the detector resolves to the same default.
func TestLoadClassMappingFromShippedLabels(t *testing.T) {
	const shipped = "../detector/labels.txt"
	if _, err := os.Stat(shipped); os.IsNotExist(err) {
		t.Skip("detector labels.txt not present next to the notifier")
	}
	got, err := loadClassMapping(envMap(map[string]string{envLabelsPath: shipped}))
	if err != nil {
		t.Fatal(err)
	}
	if want := defaultClassMapping(); !reflect.DeepEqual(got, want) {
		t.Fatalf("got %+v, want %+v", got, want)
	}
}

func TestLoadClassMappingLabelFile(t *testing.T) {
	dir := t.TempDir()
	write := func(name, contents string) string {
		path := filepath.Join(dir, name)
		if err := os.WriteFile(path, []byte(contents), 0o600); err != nil {
			t.Fatal(err)
		}
		return path
	}

	// CRLF line endings and trailing blank lines do not shift or add ids.
	coco := write("coco.txt", strings.Join(cocoLabels(), "\r\n")+"\r\n\r\n")
	got, err := loadClassMapping(envMap(map[string]string{
		envLabelsPath: coco, envClassCoveredBike: "none", envClassUncoveredBike: "motorcycle",
	}))
	if err != nil {
		t.Fatal(err)
	}
	if got.Person != 0 || got.UncoveredMotorcycle != 3 || got.CoveredMotorcycle != classNone {
		t.Fatalf("COCO label file resolved to %+v", got)
	}
	if _, err := loadClassMapping(envMap(map[string]string{envLabelsPath: coco, envClassPerson: "80", envClassCoveredBike: "none", envClassUncoveredBike: "motorcycle"})); err == nil || !strings.Contains(err.Error(), "80 classes (0-79)") {
		t.Fatalf("id 80 against an 80-line file: err=%v", err)
	}

	if _, err := loadClassMapping(envMap(map[string]string{envLabelsPath: filepath.Join(dir, "missing.txt")})); err == nil || !strings.Contains(err.Error(), "LABELS_PATH") {
		t.Fatalf("missing label file: err=%v", err)
	}
	if _, err := loadClassMapping(envMap(map[string]string{envLabelsPath: write("empty.txt", "\n\n")})); err == nil || !strings.Contains(err.Error(), "contains no labels") {
		t.Fatalf("empty label file: err=%v", err)
	}
}

// onFrame must route detections by the configured mapping, not by the default
// ids: with a COCO model, class 3 is the motorcycle and class 0 the person.
func TestOnFrameUsesConfiguredClassMapping(t *testing.T) {
	coco := classMapping{Person: 0, CoveredMotorcycle: classNone, UncoveredMotorcycle: 3, Occluders: []int{0, 1, 2, 7, 5}}
	cases := []struct {
		name       string
		classes    *classMapping
		classID    int
		wantBike   bool
		wantPerson bool
	}{
		{name: "default: class 0 is the covered motorcycle", classID: 0, wantBike: true},
		{name: "default: class 1 is the uncovered motorcycle", classID: 1, wantBike: true},
		{name: "default: class 3 is the person", classID: 3, wantPerson: true},
		{name: "COCO: class 3 is the motorcycle", classes: &coco, classID: 3, wantBike: true},
		{name: "COCO: class 0 is the person", classes: &coco, classID: 0, wantPerson: true},
		{name: "COCO: class 1 (bicycle) is neither", classes: &coco, classID: 1},
		// A detection without a class must not match the absent covered role.
		{name: "COCO: class -1 is neither", classes: &coco, classID: classNone},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			noop := dwellfsm.MachineSinkFunc(func(dwellfsm.Event) {})
			bikeM, err := dwellfsm.New(dwellfsm.Config{
				EMAAlpha: 1, EnterThreshold: 0.5, ExitThreshold: 0.25,
				DwellBeforeGone: time.Hour, RateLimit: time.Hour,
			}, noop, time.Now)
			if err != nil {
				t.Fatalf("build bike machine: %v", err)
			}
			personM, err := dwellfsm.New(personMachineConfig(), noop, time.Now)
			if err != nil {
				t.Fatalf("build person machine: %v", err)
			}
			zone := [][2]float64{{0, 0}, {100, 0}, {100, 100}, {0, 100}}
			pipeline := &spatialPipeline{
				log: discardLog(), cfg: config{Classes: tc.classes},
				bikeM: bikeM, personM: personM,
			}
			pipeline.onFrame(&loadedZones{bikePoly: zone, bufferPoly: zone}, frame{
				Detections: []detection{{ClassID: tc.classID, Confidence: 0.9, X: 0, Y: 0, W: 100, H: 100}},
			}, time.Unix(1, 0))

			if got := bikeM.State() == dwellfsm.StatePresent; got != tc.wantBike {
				t.Errorf("bike present=%v, want %v", got, tc.wantBike)
			}
			if got := personM.State() == dwellfsm.StatePresent; got != tc.wantPerson {
				t.Errorf("person present=%v, want %v", got, tc.wantPerson)
			}
		})
	}
}

func TestClassMappingObservationConfig(t *testing.T) {
	coco := classMapping{Person: 0, CoveredMotorcycle: classNone, UncoveredMotorcycle: 3, Occluders: []int{0, 1, 2, 7, 5}}
	cfg := coco.observationConfig()
	if want := map[int]struct{}{3: {}}; !reflect.DeepEqual(cfg.BikeClasses, want) {
		t.Fatalf("BikeClasses=%v, want %v", cfg.BikeClasses, want)
	}
	if want := map[int]struct{}{0: {}, 1: {}, 2: {}, 5: {}, 7: {}}; !reflect.DeepEqual(cfg.OccluderClasses, want) {
		t.Fatalf("OccluderClasses=%v, want %v", cfg.OccluderClasses, want)
	}
}

// The floor gauge mirrors the nvinfer config shipped for the default label
// set, so it is exported only for the default mapping.
func TestMetricsConfidenceFloorOnlyForDefaultMapping(t *testing.T) {
	scrape := func(metrics *notifierMetrics) string {
		store, err := newEventStore(filepath.Join(t.TempDir(), "events.jsonl"), testLogger())
		if err != nil {
			t.Fatalf("newEventStore: %v", err)
		}
		rec := httptest.NewRecorder()
		metricsHandler(metrics, store, nil, time.Now)(rec, httptest.NewRequest("GET", "/metrics", nil))
		if rec.Code != 200 {
			t.Fatalf("status=%d, want 200", rec.Code)
		}
		return rec.Body.String()
	}
	const series = "sev_notifier_detector_confidence_floor"

	withDefault := &notifierMetrics{}
	withDefault.setClasses(defaultClassMapping())
	if out := scrape(withDefault); !strings.Contains(out, series+`{class="person",class_id="3"} 0.25`) {
		t.Fatalf("default mapping: %s missing", series)
	}
	withCOCO := &notifierMetrics{}
	withCOCO.setClasses(classMapping{Person: 0, CoveredMotorcycle: classNone, UncoveredMotorcycle: 3})
	if out := scrape(withCOCO); strings.Contains(out, series) {
		t.Fatalf("COCO mapping: %s must not be exported", series)
	}
}
