'use strict';

// Camera-shift recovery: residual attribution, robust inlier selection,
// detector-vocabulary post-save prediction, fresh-baseline gating, and
// detector-geometry template recapture.
//
// The fixture uses the calibration block from
// detector/scene-zones/example.json (small_translation_max_px 7,
// automatic_recovery.max_residual_px 7, tap 320x180, frame 1920x1080) and
// five synthetic landmarks: three that agree on one small camera move, one
// repeated-feature false match (landmark_d) and one low-NCC point (landmark_e).

import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import crypto from 'node:crypto';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const W = require('./zone-repin-fit.js');
const monitor = fs.readFileSync(new URL('./monitor.html', import.meta.url), 'utf8');
// The example ships with automatic recovery off; these tests exercise the
// recovery path, so the fixture turns it on (all other limits unchanged).
const EXAMPLE_SPEC = JSON.parse(fs.readFileSync(
    new URL('../../detector/scene-zones/example.json', import.meta.url), 'utf8'));
EXAMPLE_SPEC.calibration.automatic_recovery.enabled = true;

// ---------------------------------------------------------------- fixtures --

const GATE = W.repinGateOptions(EXAMPLE_SPEC);

const GOOD = [
    'landmark_a',
    'landmark_b',
    'landmark_c',
];
const OUTLIER = 'landmark_d';
const WEAK = 'landmark_e';

// Synthetic reference positions → observed matches. The good three are
// sub-pixel matches, snapped as proposed handles; landmark_d matched a
// look-alike feature.
const FIXTURE = {
    landmark_a: { ref: [480, 240], obs: [474.09, 241.9] },
    landmark_b: { ref: [1440, 300], obs: [1434.41, 305.46] },
    landmark_c: { ref: [600, 820], obs: [591.23, 820.79] },
    landmark_d: { ref: [1320, 660], obs: [1307.94, 659.08] },
    landmark_e: { ref: [1700, 450], obs: [1691.4, 465.2] },
};

function fixtureLandmarks() {
    return Object.keys(FIXTURE).map(function (name) {
        const { ref, obs } = FIXTURE[name];
        if (name === WEAK) {
            // Low NCC: never snapped, never proposed, never blamed.
            return {
                name, reference: ref.slice(), proposed: null, include: true, recapturedAt: null,
                evidence: { confident: false, inlier: false, score: 0.41, nccMinimum: 0.55, matched: obs.slice() },
            };
        }
        return {
            name, reference: ref.slice(), proposed: obs.slice(), include: true, recapturedAt: null,
            evidence: { confident: true, inlier: true, score: name === OUTLIER ? 0.91 : 0.88, nccMinimum: 0.55, matched: obs.slice() },
        };
    });
}

function withExclusions(landmarks, excludedNames) {
    const names = new Set(excludedNames);
    return landmarks.map(function (lm) { return Object.assign({}, lm, { include: !names.has(lm.name) }); });
}

function makeTruth(rotationDegrees, scale = 1, tx = -4.62, ty = -1.87) {
    const radians = rotationDegrees * Math.PI / 180;
    return function ([x, y]) {
        const a = scale * Math.cos(radians);
        const b = scale * Math.sin(radians);
        return [a * x - b * y + tx, b * x + a * y + ty];
    };
}

function syntheticLandmarks(transform, names, refs, overrides = {}) {
    return names.map(function (name, i) {
        const p = transform(refs[i]);
        return Object.assign({
            name, reference: refs[i], proposed: p, include: true, recapturedAt: null,
            evidence: { confident: true, inlier: true, score: 0.9, nccMinimum: 0.55, matched: p },
        }, overrides[name] || {});
    });
}

const SPREAD_REFS = [[120, 140], [620, 840], [1120, 140], [1620, 840]];

// ------------------------------------------------- residual attribution (A) --

test('look-alike regression: the false match is blamed with its residual, never the low-NCC point', function () {
    const result = W.evaluateRepinFit(fixtureLandmarks(), GATE);
    assert.equal(result.ok, false);
    assert.equal(result.gate, 'outlier_included');
    assert.equal(result.worst.name, OUTLIER);
    // Pinned fixture numbers: 4.28 px all-points residual.
    assert.ok(Math.abs(result.worst.allPointsResidualPx - 4.28) < 0.005, String(result.worst.allPointsResidualPx));
    assert.ok(result.worst.residualPx > GATE.saveResidualLimitPx, 'rejected under the other three');

    assert.ok(result.message.startsWith(OUTLIER + ' disagrees by 4.3 px in the all-points fit ('), result.message);
    assert.ok(result.message.includes('save limit is 3.5 px (small_translation_max_px / 2'), result.message);
    assert.ok(!/amber|red point/i.test(result.message), 'never blames a colour');
    assert.ok(!result.message.includes(WEAK), 'the excluded low-NCC sign is not blamed');
    assert.ok(result.message.includes('repeated-feature false match'));
    assert.ok(result.message.includes('Recapture template'));

    assert.equal(result.unmatched.length, 1);
    assert.equal(result.unmatched[0].name, WEAK);
    assert.equal(result.unmatched[0].reason, 'low-ncc');

    assert.deepEqual(result.autoExcludedNames, [OUTLIER]);
    assert.deepEqual(result.inlierNames, GOOD);
    assert.equal(result.suggestion.action, 'exclude');
    assert.deepEqual(result.suggestion.names, [OUTLIER]);
    assert.equal(result.expected, null, 'no detector prediction while the save is blocked');
});

test('excluding the outlier saves; the three-point fit gives 0.267 degrees and 0.86 px', function () {
    const result = W.evaluateRepinFit(withExclusions(fixtureLandmarks(), [OUTLIER]), GATE);
    assert.equal(result.ok, true);
    assert.equal(result.gate, 'save_allowed');
    assert.deepEqual(result.inlierNames, GOOD);
    assert.deepEqual(result.operatorExcludedNames, [OUTLIER]);
    assert.ok(Math.abs(result.rotationDegrees - 0.267) < 0.0005, String(result.rotationDegrees));
    assert.ok(Math.abs(result.maxResidualPx - 0.86) < 0.005, String(result.maxResidualPx));
    assert.ok(Math.abs(result.scale - 1) < 0.0001);

    // Planned saved references: included handles keep their position; the
    // excluded arrow and the unsnapped sign are reprojected (rounded).
    const refs = result.savedReferences;
    assert.deepEqual(refs.slice(0, 3), GOOD.map(function (n) { return FIXTURE[n].obs; }));
    assert.deepEqual(refs[3], W.applySimilarity(result.transform, 1320, 660));
    assert.deepEqual(refs[4], W.applySimilarity(result.transform, 1700, 450));
});

test('prediction uses detector inputs: confident-only count, tap-pixel consensus, detector reason codes', function () {
    const result = W.evaluateRepinFit(withExclusions(fixtureLandmarks(), [OUTLIER]), GATE);
    const e = result.expected;
    // The weak sign never counts; the excluded-but-confident arrow DOES count,
    // because the detector does not know about dashboard exclusions.
    assert.equal(e.confidentLandmarks, 4);
    assert.ok(!e.confidentNames.includes(WEAK));
    // Its unchanged template still matches the look-alike ~7 px from its new
    // reference; within automatic_recovery.max_residual_px (7) that is
    // admitted only through bounded recovery, so the first sample is suspect.
    assert.equal(e.level, 'suspect');
    assert.equal(e.reason, 'automatic_registration_requires_confirmation');
    assert.equal(e.samplesToValid, 3);
    assert.ok(e.residualPx > 3.5 && e.residualPx <= 7, String(e.residualPx));

    // Recapturing the arrow at its planned position removes the look-alike:
    // the detector should then report ~0 shift relative to the new reference.
    const landmarks = withExclusions(fixtureLandmarks(), [OUTLIER]);
    landmarks[3].recapturedAt = result.savedReferences[3];
    const recaptured = W.evaluateRepinFit(landmarks, GATE).expected;
    assert.equal(recaptured.level, 'valid');
    assert.equal(recaptured.reason, 'registered');
    assert.equal(recaptured.confidentLandmarks, 4);
    assert.ok(Math.hypot(recaptured.translationX, recaptured.translationY) < 0.5);
    assert.ok(Math.abs(recaptured.rotationDegrees) < 0.01);
    assert.ok(recaptured.residualPx < 0.5);
});

test('preview uses detector vocabulary, the detector residual limits, and never invented reason codes', function () {
    const result = W.evaluateRepinFit(withExclusions(fixtureLandmarks(), [OUTLIER]), GATE);
    const p = result.preview;
    for (const needle of [
        'Post-save preview: 3 landmarks in the dashboard fit (minimum 3)',
        'max residual 0.9 px; save limit is 3.5 px (small_translation_max_px / 2',
        'rotation 0.267° (limit 0.350°)',
        'scale 0.99991 (limit ±0.0050)',
        'relative to the NEW reference (so expect ~0 shift)',
        'expected suspect (automatic_registration_requires_confirmation): 4 confident',
        '3.5 px for immediate valid; up to 7.0 px admitted by automatic_recovery.max_residual_px after 3 consistent samples',
        'spatial alerts stay paused until 3 consistent samples confirm it (automatic_registration_applied)',
        'Save moves reference coordinates only',
    ]) {
        assert.ok(p.includes(needle), 'preview contains ' + JSON.stringify(needle) + '\n' + p);
    }
    for (const invented of ['manual_repin_saved', 'incoherent_matches']) {
        assert.ok(!p.includes(invented) && !result.message.includes(invented));
        assert.ok(!fs.readFileSync(new URL('./zone-repin-fit.js', import.meta.url), 'utf8').includes(invented));
        assert.ok(!monitor.includes(invented), invented + ' must not appear in the dashboard');
    }
    for (const name of GOOD) assert.ok(p.includes(name));
});

// --------------------------------- confident-only minimum (review item 3) ---

test('hand-dragged weak-evidence points pass the geometry gate but the verdict says expected suspect: N confident', function () {
    const names = ['a', 'b', 'c', 'd'];
    const weak = { confident: false, inlier: false, score: 0.3, nccMinimum: 0.55, matched: [0, 0] };
    const landmarks = syntheticLandmarks(makeTruth(0.1), names, SPREAD_REFS, {
        c: { evidence: weak },
        d: { evidence: weak },
    });
    const result = W.evaluateRepinFit(landmarks, GATE);
    assert.equal(result.ok, true, result.message);
    assert.equal(result.expected.level, 'suspect');
    assert.equal(result.expected.reason, 'landmark_evidence_unavailable');
    assert.equal(result.expected.confidentLandmarks, 2);
    assert.ok(result.preview.includes('expected suspect: 2 confident (landmark_evidence_unavailable; the detector needs 3'), result.preview);
    assert.ok(result.preview.includes('spatial alerts stay paused (fail-closed)'), result.preview);
    assert.ok(!result.preview.includes('expected valid'));

    // Stale or missing evidence counts nothing.
    const stale = landmarks.map(function (lm) { return Object.assign({}, lm, { evidence: null }); });
    const staleResult = W.evaluateRepinFit(stale, GATE);
    assert.equal(staleResult.expected.confidentLandmarks, 0);
    assert.ok(staleResult.preview.includes('expected suspect: 0 confident'));
});

test('all four confident and coherent: prediction is valid/registered with ~0 shift', function () {
    const landmarks = syntheticLandmarks(makeTruth(0.1), ['a', 'b', 'c', 'd'], SPREAD_REFS);
    const result = W.evaluateRepinFit(landmarks, GATE);
    assert.equal(result.ok, true);
    assert.equal(result.expected.level, 'valid');
    assert.equal(result.expected.reason, 'registered');
    assert.equal(result.expected.confidentLandmarks, 4);
    assert.ok(result.preview.includes('spatial alerts resume on the first post-save sample if the detector agrees'));
});

// ------------------------------------------------- geometric look-alike ------

test('a look-alike: a 0.90-NCC match 40 px off is rejected on geometry alone and named', function () {
    const T = makeTruth(0.2, 0.9995, 3.0, -1.5);
    const names = Object.keys(FIXTURE);
    const refs = names.map(function (n) { return FIXTURE[n].ref; });
    const landmarks = syntheticLandmarks(T, names, refs);
    const lookalike = landmarks[4];
    lookalike.proposed = [lookalike.proposed[0], lookalike.proposed[1] - 40];
    lookalike.evidence = Object.assign({}, lookalike.evidence, { score: 0.90, inlier: false, matched: lookalike.proposed });
    const gate = Object.assign({}, GATE, { minInliers: 4 });
    const result = W.evaluateRepinFit(landmarks, gate);
    assert.equal(result.ok, false);
    assert.equal(result.gate, 'outlier_included');
    assert.equal(result.worst.name, WEAK);
    assert.ok(Math.abs(result.worst.residualPx - 40) < 0.5);
    assert.ok(result.message.includes('repeated-feature false match'));
    assert.deepEqual(result.autoExcludedNames, [WEAK]);
    assert.equal(result.inlierNames.length, 4);

    const saved = W.evaluateRepinFit(withExclusions(landmarks, [WEAK]), gate);
    assert.equal(saved.ok, true);
    assert.equal(saved.inlierNames.length, 4);
});

test('weak-appearance and geometric-disagreement are distinct machine-readable facts', function () {
    const landmarks = fixtureLandmarks();
    const weak = landmarks.find(function (lm) { return lm.name === WEAK; });
    const arrow = landmarks.find(function (lm) { return lm.name === OUTLIER; });
    assert.equal(W.evidenceRole(weak, null), 'match-weak-appearance');
    assert.equal(W.evidenceRole(arrow, 'rejected'), 'match-geometric-outlier');
    assert.equal(W.evidenceRole(arrow, 'adopted'), 'match-inlier');
    assert.equal(W.evidenceRole({ evidence: { confident: false, matched: null } }, null), 'unmatched');

    const weakRow = W.landmarkRowText(weak, undefined);
    assert.ok(weakRow.includes('weak appearance') && weakRow.includes('does not count toward the detector minimum'), weakRow);
    const arrowRow = W.landmarkRowText(arrow, { name: OUTLIER, residualPx: 7.2, adopted: false, appearanceStrong: true });
    assert.ok(arrowRow.includes('rejected from the fit by geometry'), arrowRow);
    assert.ok(arrowRow.includes('likely a repeated feature'), arrowRow);
    const excludedRow = W.landmarkRowText(withExclusions([arrow], [OUTLIER])[0], undefined);
    assert.ok(excludedRow.includes('excluded from the fit by the operator'), excludedRow);
});

test('role legend uses distinct shapes plus plain English — never colour alone', function () {
    const legend = W.roleLegend();
    assert.equal(new Set(legend.map(function (e) { return e.glyph; })).size, legend.length);
    assert.equal(new Set(legend.map(function (e) { return e.shape; })).size, legend.length);
    for (const entry of legend) {
        assert.ok(entry.text.length > 10);
        assert.ok(!/\b(green|amber|red)\b/i.test(entry.text), entry.text);
    }
    const stale = legend.find(function (e) { return e.role === 'stale'; });
    assert.ok(stale.text.includes('reflects the saved reference') && stale.text.includes('save, then Check alignment'));
});

// ------------------------------------------------------------------ gates ---

test('transform bounds gate: excessive rotation and scale are rejected with the exceeded value', function () {
    const rot = W.evaluateRepinFit(syntheticLandmarks(makeTruth(0.5), ['a', 'b', 'c', 'd'], SPREAD_REFS), GATE);
    assert.equal(rot.gate, 'transform_out_of_bounds');
    assert.ok(rot.message.includes('Fitted rotation 0.500° exceeds the 0.350° limit (max_rotation_degrees)'), rot.message);
    const scale = W.evaluateRepinFit(syntheticLandmarks(makeTruth(0, 1.012), ['a', 'b', 'c', 'd'], SPREAD_REFS), GATE);
    assert.equal(scale.gate, 'transform_out_of_bounds');
    assert.ok(scale.message.includes('Fitted scale 1.01200'), scale.message);
});

test('below the configured minimum the gate blocks with the count and names the operator exclusions', function () {
    const result = W.evaluateRepinFit(withExclusions(fixtureLandmarks(), [OUTLIER, 'landmark_c']), GATE);
    assert.equal(result.ok, false);
    assert.equal(result.gate, 'not_enough_landmarks');
    assert.ok(result.message.includes('Need at least 3 coherent landmarks'), result.message);
    assert.ok(result.message.includes('excluded by you'), result.message);
});

test('no coherent subset names the largest disagreement under the all-points fit', function () {
    const T = makeTruth(0.1);
    const landmarks = syntheticLandmarks(T, ['a', 'b', 'c'], SPREAD_REFS.slice(0, 3));
    [[180, -140], [-260, 210], [220, 90]].forEach(function (d, i) {
        landmarks[i].proposed = [landmarks[i].proposed[0] + d[0], landmarks[i].proposed[1] + d[1]];
    });
    const result = W.evaluateRepinFit(landmarks, GATE);
    assert.equal(result.gate, 'no_coherent_subset');
    assert.ok(result.message.includes('fits within the 3.5 px save limit'), result.message);
    assert.ok(result.message.includes(result.worst.name));
    assert.equal(result.suggestion.action, 'recapture-or-move');
});

test('evaluateRepinFit requires the caller to pass the configured save limit', function () {
    assert.throws(function () { W.evaluateRepinFit(fixtureLandmarks(), { minInliers: 3 }); }, { name: 'TypeError' });
});

// ------------------------------------------ detector policy + prediction ----

test('detectorPolicy reproduces SceneValidityChecker limits from the example calibration', function () {
    const p = W.detectorPolicy(EXAMPLE_SPEC);
    assert.deepEqual(p.tapSize, [320, 180]);
    assert.equal(p.minScale, 1 / 6);
    assert.equal(p.ordinaryResidualLimitPx, 3.5);
    assert.equal(p.admittedResidualLimitPx, 7);                 // automatic_recovery.max_residual_px
    assert.ok(Math.abs(p.consensusFinalLimitTap - 7 / 6) < 1e-12);  // max(0.75, 7 * 1/6)
    assert.ok(Math.abs(p.consensusHypothesisLimitTap - 1.75) < 1e-12);
    const disabled = JSON.parse(JSON.stringify(EXAMPLE_SPEC));
    disabled.calibration.automatic_recovery.enabled = false;
    const q = W.detectorPolicy(disabled);
    assert.equal(q.admittedResidualLimitPx, 3.5);
    assert.equal(q.consensusFinalLimitTap, 0.75);               // tap floor
    assert.equal(q.consensusHypothesisLimitTap, 1.5);
    assert.equal(q.recovery, null);
    assert.equal(W.repinGateOptions(EXAMPLE_SPEC).saveResidualLimitPx, 3.5);
});

test('predictDetectorAfterSave walks the detector decision tree with its reason codes', function () {
    const policy = W.detectorPolicy(EXAMPLE_SPEC);
    const noRecovery = W.detectorPolicy(Object.assign({}, EXAMPLE_SPEC, {
        calibration: Object.assign({}, EXAMPLE_SPEC.calibration, { automatic_recovery: { enabled: false } }),
    }));
    const refs = SPREAD_REFS;
    const entries = function (offsets, confident = [true, true, true, true]) {
        return refs.map(function (r, i) {
            const o = offsets[i] || [0, 0];
            return { name: 'n' + i, savedPx: r, recaptured: false,
                evidence: { confident: confident[i], matched: [r[0] + o[0], r[1] + o[1]] } };
        });
    };
    assert.equal(W.predictDetectorAfterSave(entries([], [true, true, false, false]), policy).reason, 'landmark_evidence_unavailable');
    assert.equal(W.predictDetectorAfterSave(entries([]), policy).reason, 'registered');
    const shifted = W.predictDetectorAfterSave(entries([[2, 0], [2, 0], [2, 0], [2, 0]]), policy);
    assert.equal(shifted.reason, 'small_translation_auto_applied');
    assert.ok(Math.abs(shifted.translationX - 2) < 1e-9);
    // A 5 px disagreement on one point: consensus keeps it (<= 7 px) but
    // above 3.5 px immediate-valid limit.
    assert.equal(W.predictDetectorAfterSave(entries([[0, 0], [6, 0]]), policy).reason, 'automatic_registration_requires_confirmation');
    assert.equal(W.predictDetectorAfterSave(entries([[0, 0], [6, 0]]), noRecovery).level, 'suspect');
    // Two of four matches far away and incoherent: consensus below minimum.
    assert.equal(W.predictDetectorAfterSave(entries([[0, 0], [0, 0], [40, 0], [0, -60]]), policy).reason, 'landmark_consensus_failed');
    // A recaptured landmark counts as confident at its saved position.
    const rec = entries([], [true, true, false, false]);
    rec[2].recaptured = true;
    assert.equal(W.predictDetectorAfterSave(rec, policy).reason, 'registered');
});

// --------------------------------------------- Swift-structure robust fit ---

// Independent transcription of SceneValidityChecker.swift fitSimilarity /
// trimmedRobustSimilarity / fitRobustSimilarity, used as the oracle.
function swiftFit(m) {
    if (m.length < 2) return null;
    const n = m.length;
    let sx = 0, sy = 0, dx = 0, dy = 0;
    for (const p of m) { sx += p[0][0]; sy += p[0][1]; dx += p[1][0]; dy += p[1][1]; }
    sx /= n; sy /= n; dx /= n; dy /= n;
    let real = 0, imag = 0, den = 0;
    for (const p of m) {
        const ux = p[0][0] - sx, uy = p[0][1] - sy, vx = p[1][0] - dx, vy = p[1][1] - dy;
        real += ux * vx + uy * vy; imag += ux * vy - uy * vx; den += ux * ux + uy * uy;
    }
    if (!(den > 1e-9)) return null;
    const a = real / den, b = imag / den;
    const tx = dx - a * sx + b * sy, ty = dy - b * sx - a * sy;
    const res = function (p) { return Math.hypot(a * p[0][0] - b * p[0][1] + tx - p[1][0], b * p[0][0] + a * p[0][1] + ty - p[1][1]); };
    return { a, b, tx, ty, res, maxResidual: Math.max(...m.map(res)) };
}
function swiftTrim(m, limit) {
    let r = m.slice();
    while (r.length >= 2) {
        const t = swiftFit(r);
        if (!t) return null;
        if (t.maxResidual <= limit) return { matches: r, t };
        let wi = 0;
        for (let i = 1; i < r.length; i++) if (t.res(r[wi]) < t.res(r[i])) wi = i;
        r.splice(wi, 1);
    }
    return null;
}
function swiftRobust(m, hyp, fin) {
    if (m.length < 2) return null;
    let best = null;
    for (let i = 0; i < m.length - 1; i++) for (let j = i + 1; j < m.length; j++) {
        const h = swiftFit([m[i], m[j]]);
        if (!h) continue;
        const c = swiftTrim(m.filter(function (p) { return h.res(p) <= hyp; }), fin);
        if (!c) continue;
        if (!best || c.matches.length > best.matches.length ||
            (c.matches.length === best.matches.length && c.t.maxResidual < best.t.maxResidual)) best = c;
    }
    return best;
}

test('fitSimilarity / fitRobustSimilarity agree with the Swift structure (incl. nil on degenerate spread)', function () {
    let seed = 0x5eed;
    const rand = function () { seed = (seed * 1103515245 + 12345) & 0x7fffffff; return seed / 0x7fffffff; };
    for (let trial = 0; trial < 300; trial++) {
        const n = 2 + (trial % 6);
        const angle = (rand() - 0.5) * 0.02, scale = 0.995 + rand() * 0.01;
        const c = scale * Math.cos(angle), s = scale * Math.sin(angle);
        const m = [];
        for (let i = 0; i < n; i++) {
            const x = rand() * 320, y = rand() * 180;
            const outlier = rand() < 0.25 ? 3 + rand() * 20 : rand() * 0.6;
            m.push([[x, y], [c * x - s * y + 2 + outlier, s * x + c * y - 1 + outlier * 0.5], 'p' + i]);
        }
        const js = W.fitSimilarity(m), sw = swiftFit(m);
        assert.ok(Math.abs(js.a - sw.a) < 1e-12 && Math.abs(js.b - sw.b) < 1e-12 && Math.abs(js.tx - sw.tx) < 1e-9);
        const jr = W.fitRobustSimilarity(m, 1.75, 7 / 6);
        const sr = swiftRobust(m, 1.75, 7 / 6);
        assert.equal(jr === null, sr === null, 'trial ' + trial);
        if (jr) {
            assert.deepEqual(jr.pairs.map(function (p) { return p[2]; }), sr.matches.map(function (p) { return p[2]; }), 'trial ' + trial);
            assert.ok(Math.abs(jr.transform.maxResidual - sr.t.maxResidual) < 1e-9);
        }
    }
    assert.equal(W.fitSimilarity([[[5, 5], [6, 6]], [[5, 5], [7, 7]]]), null, 'coincident references → null (Swift nil)');
    assert.equal(W.fitSimilarity([[[5, 5], [6, 6]]]), null, 'one pair → null');
});

// ------------------------------------------- template recapture (item 1) ----

// Independent reference for the detector's tap: nearest-neighbour at pixel
// centres of the whole image (nvvideoconvert default interpolation) + JFIF luma.
function referenceTap(image, tw, th) {
    const out = new Uint8Array(tw * th);
    for (let y = 0; y < th; y++) for (let x = 0; x < tw; x++) {
        const sx = Math.floor((x + 0.5) * image.width / tw), sy = Math.floor((y + 0.5) * image.height / th);
        const o = (sy * image.width + sx) * 4;
        out[y * tw + x] = Math.round(0.299 * image.data[o] + 0.587 * image.data[o + 1] + 0.114 * image.data[o + 2]);
    }
    return out;
}

function texturedImage(width, height) {
    const data = new Uint8ClampedArray(width * height * 4);
    let seed = 12345;
    for (let y = 0; y < height; y++) for (let x = 0; x < width; x++) {
        seed = (seed * 1103515245 + 12345) & 0x7fffffff;
        const o = (y * width + x) * 4;
        // Distinct R/G/B so the luma weights matter; per-pixel noise so a
        // wrong sampling phase or wrong scale produces different bytes.
        data[o] = (x * 7 + (seed & 63)) & 0xff;
        data[o + 1] = (y * 5 + ((seed >> 6) & 63)) & 0xff;
        data[o + 2] = ((x ^ y) + ((seed >> 12) & 63)) & 0xff;
        data[o + 3] = 255;
    }
    return { width, height, data };
}

// Transcription of SceneValidityChecker.match/ncc on a GRAY8 tap frame.
function detectorMatch(tap, tw, th, tpl, anchor, source, radius) {
    const [w, h] = [tpl.width, tpl.height];
    const mean = tpl.pixels.reduce(function (s, v) { return s + v; }, 0) / (w * h);
    const energy = tpl.pixels.reduce(function (s, v) { return s + (v - mean) * (v - mean); }, 0);
    const ncc = function (left, top) {
        let sum = 0;
        for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) sum += tap[(top + y) * tw + left + x];
        const wm = sum / (w * h);
        let num = 0, we = 0;
        for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
            const a = tpl.pixels[y * w + x] - mean, b = tap[(top + y) * tw + left + x] - wm;
            num += a * b; we += b * b;
        }
        const d = Math.sqrt(energy * we);
        return d > 1e-9 ? num / d : -1;
    };
    const rl = source[0] - anchor[0], rt = source[1] - anchor[1];
    const minX = Math.max(0, Math.floor(rl) - radius), maxX = Math.min(tw - w, Math.ceil(rl) + radius);
    const minY = Math.max(0, Math.floor(rt) - radius), maxY = Math.min(th - h, Math.ceil(rt) + radius);
    let best = -2, bx = minX, by = minY;
    for (let y = minY; y <= maxY; y++) for (let x = minX; x <= maxX; x++) {
        const s = ncc(x, y);
        if (s > best) { best = s; bx = x; by = y; }
    }
    return { score: best, left: bx, top: by, matchedX: bx + anchor[0], matchedY: by + anchor[1] };
}

test('recapture with frame_size != tap_size cuts the template from the detector tap, anchored in tap pixels', function () {
    const image = texturedImage(1920, 1080);
    const geometry = { frameSize: [1920, 1080], tapSize: [320, 180] };
    const framePoint = [483, 236];  // synthetic, between tap pixels
    const capture = W.captureTemplatePatch(image, framePoint, [16, 16], geometry);
    assert.equal(capture.ok, true, capture.error);

    // Anchor units: tap pixels. tapPoint = px * tap / frame = (80.5, 39.333);
    // integer top-left nearest tapPoint - 8 → (73, 31); anchor = tapPoint - topLeft.
    assert.deepEqual(capture.tapPoint, [80.5, 236 / 6]);
    assert.deepEqual(capture.tapTopLeft, [73, 31]);
    assert.ok(Math.abs(capture.templateAnchor[0] - 7.5) < 1e-12);
    assert.ok(Math.abs(capture.templateAnchor[1] - (236 / 6 - 31)) < 1e-12);
    assert.ok(capture.templateAnchor.every(function (v) { return v >= 0 && v < 16; }), 'anchor lies inside the 16x16 template');
    assert.equal(capture.tapTopLeft[0] + capture.templateAnchor[0], framePoint[0] * 320 / 1920);

    // Bytes equal an independently produced downsample + crop.
    const tap = referenceTap(image, 320, 180);
    const expected = new Uint8Array(256);
    for (let v = 0; v < 16; v++) for (let u = 0; u < 16; u++) expected[v * 16 + u] = tap[(31 + v) * 320 + 73 + u];
    assert.deepEqual(Array.from(capture.grayBytes), Array.from(expected));
    assert.deepEqual(Array.from(W.downsampleToTapLuma(image, 320, 180)), Array.from(tap));

    // It is NOT the old full-resolution crop around the full-resolution point.
    const fullRes = new Uint8Array(256);
    for (let v = 0; v < 16; v++) for (let u = 0; u < 16; u++) {
        const o = ((236 - 8 + v) * 1920 + (483 - 8 + u)) * 4;
        fullRes[v * 16 + u] = Math.round(0.299 * image.data[o] + 0.587 * image.data[o + 1] + 0.114 * image.data[o + 2]);
    }
    assert.notDeepEqual(Array.from(capture.grayBytes), Array.from(fullRes));

    // Detector round trip on the same tap frame: the matcher, given the
    // saved px, recovers this template exactly at the landmark.
    const source = [framePoint[0] * 320 / 1920, framePoint[1] * 180 / 1080];
    const radius = Math.ceil(84 / 6);
    const match = detectorMatch(tap, 320, 180, { width: 16, height: 16, pixels: capture.grayBytes },
        capture.templateAnchor, source, radius);
    assert.ok(match.score > 0.999999, String(match.score));
    assert.deepEqual([match.left, match.top], capture.tapTopLeft);
    assert.ok(Math.abs(match.matchedX - source[0]) < 1e-9 && Math.abs(match.matchedY - source[1]) < 1e-9);

    // Integrity fields as the proxy validates them.
    assert.equal(capture.templateSha256, crypto.createHash('sha256').update(Buffer.from(capture.grayBytes)).digest('hex'));
    assert.equal(capture.templateSha256,
        crypto.createHash('sha256').update(Buffer.from(capture.templateGrayBase64, 'base64')).digest('hex'));
    assert.equal(Buffer.from(capture.templateGrayBase64, 'base64').length, 256);
});

test('recapture maps any baseline resolution onto the tap; frame_size == tap_size is the identity case', function () {
    const image = texturedImage(64, 48);
    const capture = W.captureTemplatePatch(image, [32, 24], [9, 7], { frameSize: [64, 48], tapSize: [64, 48] });
    assert.equal(capture.ok, true, capture.error);
    assert.deepEqual(capture.tapTopLeft, [28, 21]);   // Math.round(27.5), Math.round(20.5)
    assert.deepEqual(capture.templateAnchor, [4, 3]);
    const tap = referenceTap(image, 64, 48);
    for (let v = 0; v < 7; v++) for (let u = 0; u < 9; u++) {
        assert.equal(capture.grayBytes[v * 9 + u], tap[(21 + v) * 64 + 28 + u]);
    }
});

test('recapture refuses flat patches, off-tap patches, wrong aspect ratio, and missing geometry', function () {
    const geometry = { frameSize: [1920, 1080], tapSize: [320, 180] };
    const flat = { width: 1920, height: 1080, data: new Uint8ClampedArray(1920 * 1080 * 4).fill(128) };
    const flatResult = W.captureTemplatePatch(flat, [480, 240], [16, 16], geometry);
    assert.equal(flatResult.ok, false);
    assert.ok(flatResult.error.includes('no texture'), flatResult.error);

    const image = texturedImage(1920, 1080);
    // 30 frame px from the edge is only 5 tap px — a 16x16 tap template leaves the tap.
    const offTap = W.captureTemplatePatch(image, [30, 540], [16, 16], geometry);
    assert.equal(offTap.ok, false);
    assert.ok(offTap.error.includes('tap-pixel template would leave the 320×180 detector frame'), offTap.error);

    const square = texturedImage(1080, 1080);
    assert.ok(W.captureTemplatePatch(square, [540, 540], [16, 16], geometry).error.includes('different view'));
    assert.ok(W.captureTemplatePatch(image, [480, 240], [16, 16], {}).error.includes('tap_size'));
    assert.ok(W.captureTemplatePatch(image, [480, 240], [2, 9], geometry).error.includes('larger than 2'));
});

// --------------------------------------- fresh-baseline gate ----------------

test('recapture accepts only a just-refreshed baseline-current.jpg', function () {
    const now = Date.UTC(2026, 0, 22, 12, 0, 0);
    const good = { status: 200, source: 'baseline-current.jpg', mtimeSeconds: now / 1000 - 2, serverDateMs: now, receivedAtMs: now };
    assert.equal(W.assessFreshBaseline(good).ok, true);

    const fallback = W.assessFreshBaseline(Object.assign({}, good, { source: 'baseline.jpg', mtimeSeconds: now / 1000 - 30 * 86400 }));
    assert.equal(fallback.ok, false);
    assert.ok(fallback.error.includes('baseline.jpg') && fallback.error.includes('static fallback'), fallback.error);
    assert.ok(fallback.error.includes('Template bytes were not changed'));

    const unavailable = W.assessFreshBaseline({ status: 503, source: null });
    assert.ok(!unavailable.ok && unavailable.error.includes('HTTP 503'));

    const cached = W.assessFreshBaseline(Object.assign({}, good, { mtimeSeconds: now / 1000 - 55 }));
    assert.ok(!cached.ok && cached.error.includes('55 s old'), cached.error);

    const noMtime = W.assessFreshBaseline(Object.assign({}, good, { mtimeSeconds: null }));
    assert.ok(!noMtime.ok && noMtime.error.includes('X-Snapshot-Mtime'));

    // The server's Date header wins over a skewed browser clock.
    const skewed = Object.assign({}, good, { receivedAtMs: now + 3600e3 });
    assert.equal(W.assessFreshBaseline(skewed).ok, true);
    const noDate = Object.assign({}, good, { serverDateMs: null, receivedAtMs: now + 1000 });
    assert.equal(W.assessFreshBaseline(noDate).ok, true);
});

// -------------------------------------------------------- crypto primitives --

test('sha256 matches node:crypto across padding boundaries', function () {
    for (const len of [0, 1, 2, 3, 55, 56, 57, 63, 64, 65, 119, 120, 127, 128, 129, 256, 1000]) {
        const bytes = new Uint8Array(len);
        for (let i = 0; i < len; i++) bytes[i] = (i * 31 + len * 7) & 0xff;
        assert.equal(W.sha256Hex(bytes), crypto.createHash('sha256').update(Buffer.from(bytes)).digest('hex'), 'length ' + len);
    }
    for (const text of ['', 'abc', 'The quick brown fox jumps over the lazy dog; 日本語 ✓']) {
        assert.equal(W.sha256Hex(text), crypto.createHash('sha256').update(text, 'utf8').digest('hex'));
    }
    assert.equal(W.sha256Hex('abc'), 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
});

test('base64 matches Buffer across all remainder classes', function () {
    for (let len = 0; len < 32; len++) {
        const bytes = new Uint8Array(len);
        for (let i = 0; i < len; i++) bytes[i] = (i * 83 + 5) & 0xff;
        assert.equal(W.base64FromBytes(bytes), Buffer.from(bytes).toString('base64'), 'length ' + len);
    }
});

test('moving a landmark is a coordinate change only — capture is the sole template mutation', function () {
    const built = W.buildRepinCandidates(
        [{ name: 'a', px: [10, 10], template_size: [3, 3], template_anchor: [1, 1], template_gray_b64: 'AAECAwQFBgcI', template_sha256: 'x'.repeat(64) }],
        { 0: [12, 11] }, { 0: false }, {}, false, {});
    assert.deepEqual(built[0].proposed, [12, 11]);
    assert.deepEqual(built[0].reference, [10, 10]);
    assert.equal(built[0].include, true);
    assert.equal(built[0].recapturedAt, null);
    for (const key of ['template_gray_b64', 'template_sha256', 'template_anchor']) assert.ok(!(key in built[0]));
});

// ------------------------------------------------- dashboard regression glue --

test('monitor.html no longer ships the misleading amber/red advisory', function () {
    assert.ok(!/Review the amber\/red/i.test(monitor));
});

test('monitor.html wires the shared module, fresh-baseline recapture, and the stale rule', function () {
    assert.ok(monitor.includes('<script src="/zone-repin-fit.js"></script>'));
    assert.ok(monitor.includes('id="zones-role-legend"'));
    assert.ok(monitor.includes('id="zones-repin-preview"'));
    assert.ok(monitor.includes('id="zones-repin-exclude-btn"'));
    assert.ok(monitor.includes('onclick="zonesRecaptureTemplate('));
    assert.ok(monitor.includes('onclick="zonesToggleRepinLandmark('));
    assert.ok(monitor.includes('api.evaluateRepinFit(_repinCandidates(), api.repinGateOptions(_zonesSpec))'), 'save gate uses the shared robust fit');
    assert.ok(monitor.includes('evaluation.savedReferences'), 'save writes the positions the prediction assumed');
    // Item 1: detector geometry for the crop.
    assert.ok(monitor.includes('api.captureTemplatePatch(fresh.image, position, lm.template_size || [0, 0], {'));
    assert.ok(monitor.includes('tapSize: (_zonesSpec.calibration || {}).tap_size'));
    // Item 2: recapture fetches its own fresh frame and checks provenance.
    assert.ok(monitor.includes("'/zones/baseline.jpg?fresh=1&t='"));
    assert.ok(monitor.includes("headers.get('X-Snapshot-Source')"));
    assert.ok(monitor.includes("headers.get('X-Snapshot-Mtime')"));
    assert.ok(monitor.includes('api.assessFreshBaseline('));
    // Item 5: Check alignment cannot clear the stale marker while unsaved moves exist.
    assert.ok(monitor.includes('if (requestSample && !_zonesHasUnsavedLandmarkMoves()) _zonesRegistrationStale = false;'));
    assert.ok(monitor.includes('evidence reflects the saved reference; save to re-evaluate'));
    assert.ok(monitor.includes('_zonesRegistrationStale = true'));
    assert.ok(monitor.includes('_drawPredictionDiamond'));
    assert.ok(monitor.includes('_drawObservedGlyph'));
    assert.ok(monitor.includes('aria-live="assertive"'));
    assert.ok(monitor.includes('aria-live="polite"'));
    assert.ok(monitor.includes("item.setAttribute('aria-label', repinApi.landmarkRowText("));
});
