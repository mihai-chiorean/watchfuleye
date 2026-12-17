/**
 * event-phrasing.test.mjs — tests for the presence event wording formatter.
 *
 * Run: node event-phrasing.test.mjs
 * Exits non-zero on first failure. No test framework — mirrors the repo's
 * dependency-light JS convention (dashboard-auth.js self-test), but runnable
 * headless in Node (no `window`).
 */
import assert from 'node:assert/strict';
import { eventPhrase, streamFields, zonePhrase } from './event-phrasing.js';

let passed = 0;
function t(name, fn) {
  try {
    fn();
    passed += 1;
  } catch (err) {
    console.error(`FAIL: ${name}`);
    console.error(err.message);
    process.exit(1);
  }
}

// --- streamFields: right-anchored, prefix-immune ---------------------------

t('streamFields parses canonical 6-field key', () => {
  const f = streamFields('tenant/site/camera/motorcycle-buffer-zone/person/7');
  assert.equal(f.camera, 'camera');
  assert.equal(f.zone, 'motorcycle-buffer-zone');
  assert.equal(f.objectClass, 'person');
  assert.equal(f.track, '7');
});

t('streamFields tolerates the //camera/... String() form', () => {
  // The notifier's StreamID.String() emits leading empty segments: "//camera/zone/obj/".
  const f = streamFields('//camera/motorcycle-zone/motorcycle/');
  assert.equal(f.zone, 'motorcycle-zone');
  assert.equal(f.objectClass, 'motorcycle');
});

t('streamFields handles legacy bare 3-segment camera/zone/object', () => {
  // No trailing track slot — object must still resolve to the last segment.
  const f = streamFields('cam1/yard/motorcycle');
  assert.equal(f.camera, 'cam1');
  assert.equal(f.zone, 'yard');
  assert.equal(f.objectClass, 'motorcycle');
  assert.equal(f.track, '');
});

t('streamFields handles canonical 4-field with empty track', () => {
  const f = streamFields('cam1/yard/motorcycle/');
  assert.equal(f.camera, 'cam1');
  assert.equal(f.zone, 'yard');
  assert.equal(f.objectClass, 'motorcycle');
});

// --- zonePhrase ------------------------------------------------------------

t('zonePhrase maps buffer zone', () => {
  assert.equal(zonePhrase('//camera/motorcycle-buffer-zone/person/'), 'buffer zone');
});

t('zonePhrase maps motorcycle-zone to "the zone"', () => {
  assert.equal(zonePhrase('//camera/motorcycle-zone/motorcycle/'), 'the zone');
});

// --- eventPhrase: plain dwell transitions ----------------------------------

t('person present in buffer zone', () => {
  const { headline, category } = eventPhrase({
    kind: 'present',
    stream_id: '//camera/motorcycle-buffer-zone/person/',
    metadata: {},
  });
  assert.equal(headline, 'Person in buffer zone — present');
  assert.equal(category, 'dwell');
});

t('motorcycle absent = left the zone', () => {
  const { headline } = eventPhrase({
    kind: 'absent',
    stream_id: '//camera/motorcycle-zone/motorcycle/',
    metadata: {},
  });
  assert.equal(headline, 'Motorcycle — left the zone');
});

t('motorcycle gone from zone', () => {
  const { headline } = eventPhrase({
    kind: 'gone',
    stream_id: '//camera/motorcycle-zone/motorcycle/',
    metadata: {},
  });
  assert.equal(headline, 'Motorcycle — gone from zone');
});

t('metadata object_class overrides the stream segment', () => {
  const { headline } = eventPhrase({
    kind: 'present',
    stream_id: '//camera/motorcycle-zone/motorcycle/',
    metadata: { object_class: 'covered_motorcycle' },
  });
  assert.equal(headline, 'Covered Motorcycle in the zone — present');
});

// --- eventPhrase: alert-class events win over kind -------------------------

t('person_at_bike alert with dwell', () => {
  const { headline, category } = eventPhrase({
    kind: 'present',
    stream_id: '//camera/motorcycle-buffer-zone/person/',
    metadata: { alert: 'person_at_bike', dwell_confirmed: '15s' },
  });
  assert.equal(headline, 'PERSON AT BIKE (dwell 15s)');
  assert.equal(category, 'person_at_bike');
});

t('interaction alert uses observable summary', () => {
  const { headline, category } = eventPhrase({
    kind: 'present',
    stream_id: '//camera/motorcycle-buffer-zone/person/',
    metadata: {
      alert: 'interaction_observed',
      'interaction.summary': 'Person stayed near the bike; cover state changed',
    },
  });
  assert.equal(headline, 'INTERACTION OBSERVED: Person stayed near the bike; cover state changed');
  assert.equal(category, 'interaction');
});

t('tamper crouch posture', () => {
  const { headline, category } = eventPhrase({
    kind: 'present',
    stream_id: '//camera/motorcycle-buffer-zone/person/',
    metadata: { alert: 'tamper_posture', path: 'crouch', tier: 'deep', hw: '2.10' },
  });
  assert.equal(headline, 'TAMPER: crouched at bike (deep)');
  assert.equal(category, 'tamper');
});

t('tamper track-drop path', () => {
  const { headline } = eventPhrase({
    kind: 'absent',
    stream_id: '//camera/motorcycle-buffer-zone/person/',
    metadata: { alert: 'tamper_posture', path: 'trackdrop' },
  });
  assert.equal(headline, 'TAMPER: track dropped at bike');
});

// --- robustness: never emit a raw slash tuple ------------------------------

t('never leaks a raw slash tuple in the headline', () => {
  for (const kind of ['present', 'absent', 'gone', '']) {
    const { headline } = eventPhrase({
      kind,
      stream_id: '//camera/motorcycle-buffer-zone/person/',
      metadata: {},
    });
    assert.ok(!headline.includes('//'), `headline leaked tuple: ${headline}`);
    assert.ok(!/motorcycle-buffer-zone/.test(headline), `headline leaked zone slug: ${headline}`);
  }
});

t('empty/garbage event degrades gracefully', () => {
  const { headline } = eventPhrase({});
  assert.equal(typeof headline, 'string');
  assert.ok(headline.length > 0);
});

t('category is emitted so consumers can style alerts distinctly', () => {
  // Alert precedence: a person_at_bike/tamper event whose raw kind is "present"
  // must report an alert category (not dwell), so the row does not read as a
  // routine green "present".
  assert.equal(
    eventPhrase({ kind: 'present', stream_id: '//d/motorcycle-buffer-zone/person/', metadata: { alert: 'interaction_observed' } }).category,
    'interaction',
  );
  assert.equal(
    eventPhrase({ kind: 'present', stream_id: '//d/motorcycle-buffer-zone/person/', metadata: { alert: 'person_at_bike' } }).category,
    'person_at_bike',
  );
  assert.equal(
    eventPhrase({ kind: 'present', stream_id: '//d/motorcycle-buffer-zone/person/', metadata: { alert: 'tamper_posture', path: 'crouch' } }).category,
    'tamper',
  );
  assert.equal(
    eventPhrase({ kind: 'present', stream_id: '//d/motorcycle-zone/motorcycle/', metadata: {} }).category,
    'dwell',
  );
});

console.log(`event-phrasing: ${passed} tests passed`);
