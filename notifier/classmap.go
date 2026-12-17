package main

import (
	"fmt"
	"os"
	"strconv"
	"strings"

	observationclassifier "github.com/mihai-chiorean/watchfuleye/notifier/observation"
)

// Class roles. The notifier gives meaning to a handful of the detector's
// class ids; which id plays which role depends on the model, so the mapping
// comes from the environment:
//
//	CLASS_PERSON                the person class
//	CLASS_COVERED_MOTORCYCLE    a motorcycle under a cover, or "none"
//	CLASS_UNCOVERED_MOTORCYCLE  a motorcycle without a cover, or "none"
//	CLASS_OCCLUDERS             comma-separated classes that can hide the bike
//	LABELS_PATH                 the model's label file (one name per line,
//	                            in class-id order); optional
//
// Each value is a class id or, when LABELS_PATH is set, a label name. Unset
// values default to the names below when a label file is loaded and to the
// ids of the default 11-class label set (detector/labels.txt) otherwise.
// Anything that does not resolve is a startup error: a wrong mapping alerts
// on the wrong objects without any other symptom.
const (
	envLabelsPath          = "LABELS_PATH"
	envClassPerson         = "CLASS_PERSON"
	envClassCoveredBike    = "CLASS_COVERED_MOTORCYCLE"
	envClassUncoveredBike  = "CLASS_UNCOVERED_MOTORCYCLE"
	envClassOccluders      = "CLASS_OCCLUDERS"
	classNoneValue         = "none"
	classNone              = -1
	defaultNamePerson      = "person"
	defaultNameCoveredBike = "covered_motorcycle"
	defaultNameUncovered   = "uncovered_motorcycle"
	defaultNamesOccluders  = "person,bicycle,car,truck,bus"
	legacyOccluderClassIDs = "3,4,5,7,8"
)

// classMapping is the resolved role-to-class-id table. A motorcycle role the
// model does not have is classNone.
type classMapping struct {
	Person              int
	CoveredMotorcycle   int
	UncoveredMotorcycle int
	Occluders           []int
}

// defaultClassMapping is the mapping for the default 11-class label set.
func defaultClassMapping() classMapping {
	return classMapping{
		Person:              classPerson,
		CoveredMotorcycle:   classCoveredMotorcycle,
		UncoveredMotorcycle: classUncoveredMotorcycle,
		Occluders:           []int{3, 4, 5, 7, 8},
	}
}

// isBike returns true for either motorcycle variant.
func (m classMapping) isBike(classID int) bool {
	return classID != classNone && (classID == m.CoveredMotorcycle || classID == m.UncoveredMotorcycle)
}

// bikeClassName names a motorcycle class id for interaction evidence.
func (m classMapping) bikeClassName(classID int) string {
	if classID == m.UncoveredMotorcycle {
		return defaultNameUncovered
	}
	return defaultNameCoveredBike
}

// isDefault reports whether the three alert roles use the default label set's
// ids.
func (m classMapping) isDefault() bool {
	return m.Person == classPerson &&
		m.CoveredMotorcycle == classCoveredMotorcycle &&
		m.UncoveredMotorcycle == classUncoveredMotorcycle
}

// observationConfig is the classifier's default config with this mapping's
// classes.
func (m classMapping) observationConfig() observationclassifier.Config {
	cfg := observationclassifier.DefaultConfig()
	cfg.BikeClasses = map[int]struct{}{}
	for _, id := range []int{m.CoveredMotorcycle, m.UncoveredMotorcycle} {
		if id != classNone {
			cfg.BikeClasses[id] = struct{}{}
		}
	}
	cfg.OccluderClasses = map[int]struct{}{}
	for _, id := range m.Occluders {
		cfg.OccluderClasses[id] = struct{}{}
	}
	return cfg
}

// loadClassMapping resolves the mapping from the environment. getenv is
// os.Getenv in production.
func loadClassMapping(getenv func(string) string) (classMapping, error) {
	var labels []string
	if path := strings.TrimSpace(getenv(envLabelsPath)); path != "" {
		var err error
		if labels, err = readLabels(path); err != nil {
			return classMapping{}, err
		}
	}
	return resolveClassMapping(getenv, labels)
}

// readLabels reads a label file: one class name per line, line N-1 naming
// class id N. Blank lines keep their id, as they do in nvinfer; only trailing
// ones are dropped.
func readLabels(path string) ([]string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("%s: %w", envLabelsPath, err)
	}
	labels := strings.Split(string(data), "\n")
	for i := range labels {
		labels[i] = strings.TrimSpace(labels[i])
	}
	for len(labels) > 0 && labels[len(labels)-1] == "" {
		labels = labels[:len(labels)-1]
	}
	if len(labels) == 0 {
		return nil, fmt.Errorf("%s=%s contains no labels", envLabelsPath, path)
	}
	return labels, nil
}

// resolveClassMapping resolves every role. labels is nil when no label file
// is available.
func resolveClassMapping(getenv func(string) string, labels []string) (classMapping, error) {
	var m classMapping
	var err error
	if m.Person, err = resolveClass(envClassPerson, getenv(envClassPerson), defaultNamePerson, classPerson, labels, false); err != nil {
		return classMapping{}, err
	}
	if m.CoveredMotorcycle, err = resolveClass(envClassCoveredBike, getenv(envClassCoveredBike), defaultNameCoveredBike, classCoveredMotorcycle, labels, true); err != nil {
		return classMapping{}, err
	}
	if m.UncoveredMotorcycle, err = resolveClass(envClassUncoveredBike, getenv(envClassUncoveredBike), defaultNameUncovered, classUncoveredMotorcycle, labels, true); err != nil {
		return classMapping{}, err
	}

	occluders := strings.TrimSpace(getenv(envClassOccluders))
	occludersSource := envClassOccluders + "=" + occluders
	if occluders == "" {
		occluders = legacyOccluderClassIDs
		if labels != nil {
			occluders = defaultNamesOccluders
		}
		occludersSource = envClassOccluders + " default " + occluders
	}
	for _, item := range strings.Split(occluders, ",") {
		item = strings.TrimSpace(item)
		if item == "" {
			return classMapping{}, fmt.Errorf("%s has an empty entry", occludersSource)
		}
		// The item is passed as an explicit value, so a name missing from the
		// label file is reported against the list it came from.
		id, err := resolveClass(envClassOccluders, item, "", 0, labels, false)
		if err != nil {
			return classMapping{}, fmt.Errorf("%s: %w", occludersSource, err)
		}
		m.Occluders = append(m.Occluders, id)
	}

	if m.CoveredMotorcycle == classNone && m.UncoveredMotorcycle == classNone {
		return classMapping{}, fmt.Errorf("%s and %s are both %q: at least one motorcycle class is required", envClassCoveredBike, envClassUncoveredBike, classNoneValue)
	}
	if m.CoveredMotorcycle != classNone && m.CoveredMotorcycle == m.UncoveredMotorcycle {
		return classMapping{}, fmt.Errorf("%s and %s both resolve to class id %d; set the one the model lacks to %q", envClassCoveredBike, envClassUncoveredBike, m.CoveredMotorcycle, classNoneValue)
	}
	if m.isBike(m.Person) {
		return classMapping{}, fmt.Errorf("%s resolves to class id %d, which is also a motorcycle class", envClassPerson, m.Person)
	}
	seen := map[int]bool{}
	for _, id := range m.Occluders {
		if m.isBike(id) {
			return classMapping{}, fmt.Errorf("%s contains class id %d, which is a motorcycle class", occludersSource, id)
		}
		if seen[id] {
			return classMapping{}, fmt.Errorf("%s lists class id %d more than once", occludersSource, id)
		}
		seen[id] = true
	}
	return m, nil
}

// resolveClass resolves one role value to a class id. An empty raw value
// takes the default: defaultName when labels are loaded, legacyID otherwise.
func resolveClass(env, raw, defaultName string, legacyID int, labels []string, optional bool) (int, error) {
	raw = strings.TrimSpace(raw)
	source := env + "=" + raw
	if raw == "" {
		if labels == nil {
			return legacyID, nil
		}
		raw = defaultName
		source = env + " default " + strconv.Quote(raw)
	}
	hint := "set " + env + " to a label name or a class id"
	if optional {
		hint += ", or to " + strconv.Quote(classNoneValue) + " if the model has no such class"
	}

	if raw == classNoneValue {
		if !optional {
			return 0, fmt.Errorf("%s: this class is required; %s", source, hint)
		}
		return classNone, nil
	}
	if id, err := strconv.Atoi(raw); err == nil {
		if id < 0 {
			return 0, fmt.Errorf("%s: a class id cannot be negative", source)
		}
		if labels != nil && id >= len(labels) {
			return 0, fmt.Errorf("%s: class id out of range, the label file has %d classes (0-%d)", source, len(labels), len(labels)-1)
		}
		return id, nil
	}
	if labels == nil {
		return 0, fmt.Errorf("%s: a label name needs %s; set it to the model's label file or use a class id", source, envLabelsPath)
	}
	found := classNone
	for id, label := range labels {
		if label != raw {
			continue
		}
		if found != classNone {
			return 0, fmt.Errorf("%s: the label file has this name at class ids %d and %d; use a class id", source, found, id)
		}
		found = id
	}
	if found == classNone {
		return 0, fmt.Errorf("%s: no such name in the label file; %s", source, hint)
	}
	return found, nil
}
