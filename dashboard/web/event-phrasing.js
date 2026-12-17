/**
 * event-phrasing.js — human-readable wording for presence events.
 *
 * PURE, DOM-FREE, DEPENDENCY-FREE. Maps a presence event
 * (kind + stream_id + metadata) to a single operator-facing sentence so the
 * dashboard stops rendering raw StreamID tuples like
 * "//camera/motorcycle-buffer-zone/person/" as row labels.
 *
 * The raw tuple is intentionally NOT produced here — callers keep it for the
 * detail view / tooltip. This module only produces the headline sentence.
 *
 * Wording contract (examples):
 *   present  person   buffer  → "Person in buffer zone — present"
 *   absent   motorcycle zone  → "Motorcycle — left the zone"
 *   gone     motorcycle zone  → "Motorcycle — gone from zone"
 *   alert=person_at_bike      → "PERSON AT BIKE (dwell 15s)"
 *   alert=tamper_posture      → "TAMPER: crouched at bike"
 *   alert=interaction_observed → "INTERACTION OBSERVED: …"
 *
 * Consumed by dashboard-auth.js (live feed) and monitor.html (history rows).
 * Node-importable for tests; browser-loadable as a plain module.
 *
 * @module event-phrasing
 */

// Right-anchored stream_id parse. Canonical notifier stream key is
// tenant/site/camera/zone/object_class/track (6 fields, v0.2.1+); also tolerates
// the legacy 4-field camera/zone/object_class/track. Right-anchoring makes it
// immune to the presence/absence of the two-field tenancy prefix and to leading empty
// segments from the "//camera/..." String() form. Trailing track is empty for
// zone-level streams.
//
// Compatibility case: a legacy zone-level id written WITHOUT the trailing track
// slot ("camera/zone/object", exactly 3 non-empty segments, no leading/trailing
// empties) has no track field. Right-anchoring alone would read its object as
// the track. Detect that bare 3-segment shape and shift so object_class still
// resolves to the last segment. The canonical String()/Key() forms (which carry
// the trailing track slot, empty or not) are unaffected.
function streamFields(streamId) {
  const p = String(streamId || '').split('/');
  const nonEmpty = p.filter((s) => s !== '').length;
  // Bare legacy "camera/zone/object": 3 segments, none empty → no track slot.
  if (p.length === 3 && nonEmpty === 3) {
    return { track: '', objectClass: p[2], zone: p[1], camera: p[0], asset: '', org: '' };
  }
  const at = (i) => p[p.length - i] || '';
  return {
    track: at(1),
    objectClass: at(2),
    zone: at(3),
    camera: at(4),
    asset: at(5),
    org: at(6),
  };
}

// Title-case a slug segment: "motorcycle-buffer-zone" → "Motorcycle Buffer Zone".
// Used only for object/zone fragments, never for whole tuples.
function _titleize(slug) {
  return String(slug || '')
    .replace(/[_-]+/g, ' ')
    .trim()
    .replace(/\b\w/g, (c) => c.toUpperCase());
}

// Object noun for the headline. Prefers explicit metadata object_class, else the
// stream segment. Motorcycle stays "Motorcycle"; person stays "Person".
function objectNoun(streamId, metadata) {
  const raw =
    (metadata && (metadata.object_class || metadata.class)) ||
    streamFields(streamId).objectClass ||
    'object';
  return _titleize(raw);
}

// Friendly zone phrase. "motorcycle-buffer-zone" → "buffer zone";
// "motorcycle-zone" → "the zone". Anything else falls back to the titleized slug
// lower-cased so the sentence reads naturally.
function zonePhrase(streamId) {
  const zone = streamFields(streamId).zone;
  if (!zone) return '';
  if (/buffer/i.test(zone)) return 'buffer zone';
  if (/motorcycle-?zone/i.test(zone) || /^zone$/i.test(zone)) return 'the zone';
  return _titleize(zone).toLowerCase();
}

// Full headline for a plain present/absent/gone dwell transition, zone-aware.
// Each kind gets its own sentence shape so the phrasing reads naturally:
//   present → "Person in buffer zone — present"   (subject+location, then state)
//   absent  → "Motorcycle — left the zone"        (subject, then departure verb)
//   gone    → "Motorcycle — gone from zone"
function _dwellHeadline(noun, kind, zonePhr) {
  const inZone = zonePhr ? ' ' + zonePhr : '';
  switch (kind) {
    case 'present':
      return zonePhr ? `${noun} in ${zonePhr} — present` : `${noun} — present`;
    case 'absent':
      return zonePhr === 'the zone' ? `${noun} — left the zone` : `${noun} — left${inZone}`;
    case 'gone':
      return zonePhr === 'the zone'
        ? `${noun} — gone from zone`
        : `${noun} — gone${inZone ? ' from' + inZone : ''}`;
    default:
      return kind ? `${noun} — ${kind}` : noun;
  }
}

/**
 * eventPhrase(evt) → { headline, category }.
 *
 * headline: the single operator sentence for the row label.
 * category: 'interaction' | 'tamper' | 'person_at_bike' | 'dwell' — lets callers pick a badge
 *           class without re-deriving. Alert-class events win over the raw kind.
 *
 * @param {{kind?:string, stream_id?:string, metadata?:object}} evt
 * @returns {{headline:string, category:string}}
 */
function eventPhrase(evt) {
  const e = evt || {};
  const md = e.metadata || {};

  // Alert-class events carry an explicit "alert" marker and take precedence over
  // the underlying present/absent kind — they are what the operator cares about.
  switch (md.alert) {
    case 'interaction_observed': {
      const summary = String(md['interaction.summary'] || '').trim();
      return {
        headline: summary ? `INTERACTION OBSERVED: ${summary}` : 'INTERACTION OBSERVED AT BIKE',
        category: 'interaction',
      };
    }
    case 'tamper_posture': {
      const path = md.path || '';
      // path distinguishes the tamper trigger: a crouch/bend posture vs a
      // track-drop (person's track vanished while at the bike). Fall back to a
      // generic tamper sentence for an unknown/blank path.
      let what;
      if (/track/i.test(path)) what = 'track dropped at bike';
      else if (/crouch|bend|posture/i.test(path)) what = 'crouched at bike';
      else what = 'suspicious posture at bike';
      const tier = md.tier ? ` (${md.tier})` : '';
      return { headline: `TAMPER: ${what}${tier}`, category: 'tamper' };
    }
    case 'person_at_bike': {
      const dwell = md.dwell_confirmed ? ` (dwell ${md.dwell_confirmed})` : '';
      return { headline: `PERSON AT BIKE${dwell}`, category: 'person_at_bike' };
    }
    default:
      break;
  }

  // Plain dwell transition.
  const noun = objectNoun(e.stream_id, md);
  const zonePhr = zonePhrase(e.stream_id);
  const headline = _dwellHeadline(noun, e.kind, zonePhr);
  return { headline, category: 'dwell' };
}

// ES module: consumed by dashboard-auth.js (type="module") and monitor.html's
// module script in the browser, and imported directly by the Node test runner
// (node runs .js as ESM when the import specifier resolves to this file from an
// .mjs test, or via `node --input-type=module`). No CommonJS shim — the repo's
// browser scripts are all ESM.
export { eventPhrase, streamFields, objectNoun, zonePhrase };
