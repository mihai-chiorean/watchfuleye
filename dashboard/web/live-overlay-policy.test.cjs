'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const policy = require('./live-overlay-policy.js');

test('policy module exposes the same DOM-free API through its browser UMD path', () => {
    const source = fs.readFileSync(require.resolve('./live-overlay-policy.js'), 'utf8');
    const context = {};
    vm.runInNewContext(source, context);
    assert.equal(typeof context.LiveOverlayPolicy.decideMsePlayback, 'function');
    assert.equal(typeof context.LiveOverlayPolicy.selectV1CanaryFrame, 'function');
    assert.equal(source.includes('document.'), false);
});

function mse(lagSeconds, catchingUp = false) {
    return policy.decideMsePlayback({
        ranges: [{ start: 95, end: 100 }],
        currentTime: 100 - lagSeconds,
        catchingUp,
    });
}

test('MSE controller enters catch-up at 250 ms and targets a 100 ms lag', () => {
    assert.equal(mse(0.249).catchingUp, false);
    const entered = mse(0.25);
    assert.equal(entered.catchingUp, true);
    assert.ok(Math.abs(entered.playbackRate - 1.15) < 1e-12);

    const exited = mse(0.10, true);
    assert.equal(exited.catchingUp, false);
    assert.equal(exited.playbackRate, 1);
});

test('MSE controller keeps hysteresis between enter and exit thresholds', () => {
    assert.equal(mse(0.20, false).playbackRate, 1);
    const remainsCatchingUp = mse(0.20, true);
    assert.equal(remainsCatchingUp.catchingUp, true);
    assert.ok(Math.abs(remainsCatchingUp.playbackRate - 1.10) < 1e-12);
});

test('MSE catch-up rate is clamped to 1.0 through 1.5', () => {
    assert.equal(mse(0.61).playbackRate, 1.5);
    assert.equal(mse(-0.05, true).playbackRate, 1);
});

test('MSE controller hard-seeks at five seconds and outside the final range', () => {
    const hardSeek = policy.decideMsePlayback({
        ranges: [{ start: 90, end: 100 }],
        currentTime: 95,
        catchingUp: true,
    });
    assert.equal(hardSeek.reason, 'hard_seek');
    assert.equal(hardSeek.seekTo, 99.9);
    assert.equal(hardSeek.catchingUp, false);

    const outside = policy.decideMsePlayback({
        ranges: [{ start: 10, end: 10.05 }],
        currentTime: 9.99,
    });
    assert.equal(outside.reason, 'outside_final_range');
    assert.equal(outside.seekTo, 10);
});

test('MSE controller keeps a five-second back buffer and no-ops without ranges', () => {
    const decision = policy.decideMsePlayback({
        ranges: [{ start: 2, end: 12 }],
        currentTime: 11.9,
    });
    assert.deepEqual(decision.remove, { start: 2, end: 7 });

    assert.deepEqual(policy.decideMsePlayback({ ranges: [], currentTime: 0 }), {
        kind: 'noop',
        reason: 'no_buffered_range',
        lagSeconds: null,
        catchingUp: false,
        playbackRate: null,
        seekTo: null,
        remove: null,
    });
});

test('MSE trim waits for the 250 ms minimum progress boundary', () => {
    assert.equal(policy.MSE_MIN_TRIM_PROGRESS_SECONDS, 0.25);

    function removeAt(bufferEnd) {
        return policy.decideMsePlayback({
            ranges: [{ start: 0, end: bufferEnd }],
            currentTime: bufferEnd - 0.1,
        }).remove;
    }

    assert.equal(removeAt(5.249), null);
    assert.deepEqual(removeAt(5.25), { start: 0, end: 0.25 });
    const aboveBoundary = removeAt(5.251);
    assert.equal(aboveBoundary.start, 0);
    assert.ok(Math.abs(aboveBoundary.end - 0.251) < 1e-12);
});

function canaryEntry(ptsNs, detections = [{ classId: 3 }]) {
    return {
        schema: 'swift-edge-vision.detection-frame/v1',
        frameNum: 42,
        ptsNs,
        rtpTimestamp90k: 1234,
        timestampMs: 1_788_000_000_000,
        detections,
    };
}

test('v1 canary accepts inclusive positive and negative 100 ms residual boundaries', () => {
    for (const signedResidualNs of [-100_000_000, 100_000_000]) {
        const entry = canaryEntry(1_000_000_000 + signedResidualNs);
        const decision = policy.selectV1CanaryFrame({
            rvfcAvailable: true,
            calibrationOffsetNs: 0,
            mediaTimeNs: 1_000_000_000,
            ring: [entry],
        });
        assert.equal(decision.matched, true);
        assert.equal(decision.selected, entry);
        assert.equal(decision.signedResidualNs, signedResidualNs);
        assert.equal(decision.absoluteResidualNs, 100_000_000);
    }
});

test('v1 canary selects the nearest valid PTS and preserves its identity fields', () => {
    const farther = canaryEntry(1_080_000_000);
    farther.frameNum = 41;
    const nearest = canaryEntry(1_020_000_000);
    nearest.frameNum = 42;
    nearest.streamEpoch = 'diagnostic-only-v1-field';

    const decision = policy.selectV1CanaryFrame({
        rvfcAvailable: true,
        calibrationOffsetNs: 0,
        mediaTimeNs: 1_000_000_000,
        ring: [farther, nearest],
    });

    assert.equal(decision.matched, true);
    assert.equal(decision.selected, nearest);
    assert.equal(decision.selected.frameNum, 42);
    assert.equal(decision.selected.streamEpoch, 'diagnostic-only-v1-field');
    assert.equal(decision.signedResidualNs, 20_000_000);
});

test('v1 canary suppresses an equal-distance tie between distinct PTS candidates', () => {
    const older = canaryEntry(950_000_000);
    older.frameNum = 41;
    const newer = canaryEntry(1_050_000_000);
    newer.frameNum = 42;

    const decision = policy.selectV1CanaryFrame({
        rvfcAvailable: true,
        calibrationOffsetNs: 0,
        mediaTimeNs: 1_000_000_000,
        ring: [older, newer],
    });

    assert.equal(decision.matched, false);
    assert.equal(decision.selected, null);
    assert.equal(decision.absoluteResidualNs, 50_000_000);
    assert.equal(decision.suppressionReason, 'ambiguous_candidate');
});

test('v1 canary coalesces deeply identical same-PTS duplicates', () => {
    const first = canaryEntry(1_000_000_000);
    first.frameNum = 42;
    const duplicate = canaryEntry(1_000_000_000);
    duplicate.frameNum = 42;

    const decision = policy.selectV1CanaryFrame({
        rvfcAvailable: true,
        calibrationOffsetNs: 0,
        mediaTimeNs: 1_000_000_000,
        ring: [first, duplicate],
    });

    assert.equal(decision.matched, true);
    assert.equal(decision.selected, first);
    assert.equal(decision.suppressionReason, 'none');
});

test('v1 canary suppresses conflicting same-PTS payloads deterministically', () => {
    const first = canaryEntry(1_000_000_000, [{ classId: 3, confidence: 0.9 }]);
    const conflicting = canaryEntry(1_000_000_000, [{ classId: 5, confidence: 0.9 }]);

    const decision = policy.selectV1CanaryFrame({
        rvfcAvailable: true,
        calibrationOffsetNs: 0,
        mediaTimeNs: 1_000_000_000,
        ring: [first, conflicting],
    });

    assert.equal(decision.matched, false);
    assert.equal(decision.selected, null);
    assert.equal(decision.absoluteResidualNs, 0);
    assert.equal(decision.suppressionReason, 'conflicting_same_pts');
});

test('v1 canary suppresses over-budget, uncalibrated, and no-RVFC frames', () => {
    const overBudget = policy.selectV1CanaryFrame({
        rvfcAvailable: true,
        calibrationOffsetNs: 0,
        mediaTimeNs: 1_000_000_000,
        ring: [canaryEntry(1_100_000_001)],
    });
    assert.equal(overBudget.matched, false);
    assert.equal(overBudget.suppressionReason, 'over_budget');

    const uncalibrated = policy.selectV1CanaryFrame({
        rvfcAvailable: true,
        calibrationOffsetNs: null,
        mediaTimeNs: 1_000_000_000,
        ring: [canaryEntry(1_000_000_000)],
    });
    assert.equal(uncalibrated.suppressionReason, 'before_calibration');

    const noRvfc = policy.selectV1CanaryFrame({
        rvfcAvailable: false,
        calibrationOffsetNs: 0,
        mediaTimeNs: 1_000_000_000,
        ring: [canaryEntry(1_000_000_000)],
    });
    assert.equal(noRvfc.suppressionReason, 'no_rvfc');
});

test('v1 canary suppresses invalid timing and invalid selected metadata', () => {
    const invalidTiming = policy.selectV1CanaryFrame({
        rvfcAvailable: true,
        calibrationOffsetNs: 0,
        mediaTimeNs: Number.NaN,
        ring: [],
    });
    assert.equal(invalidTiming.suppressionReason, 'invalid_timing');

    const invalidPts = policy.selectV1CanaryFrame({
        rvfcAvailable: true,
        calibrationOffsetNs: 0,
        mediaTimeNs: 1,
        ring: [canaryEntry(-1)],
    });
    assert.equal(invalidPts.suppressionReason, 'invalid_metadata');

    const missingDetections = canaryEntry(1);
    delete missingDetections.detections;
    const invalidPayload = policy.selectV1CanaryFrame({
        rvfcAvailable: true,
        calibrationOffsetNs: 0,
        mediaTimeNs: 1,
        ring: [missingDetections],
    });
    assert.equal(invalidPayload.suppressionReason, 'invalid_metadata');
});

test('v1 canary treats a matched empty detection array as a valid clear', () => {
    const empty = canaryEntry(500, []);
    const decision = policy.selectV1CanaryFrame({
        rvfcAvailable: true,
        calibrationOffsetNs: 0,
        mediaTimeNs: 500,
        ring: [empty],
    });
    assert.equal(decision.matched, true);
    assert.equal(decision.suppressionReason, 'none');
    assert.deepEqual(decision.selected.detections, []);
});

test('v1 canary reset clears calibration, decisions, and the full ring', () => {
    const ring = [canaryEntry(500)];
    const state = policy.createV1CanaryState(ring);
    state.calibrationOffsetNs = 123;
    state.noMatchSince = 456;
    state.lastDecision = { matched: true };

    assert.equal(policy.resetV1CanaryState(state), state);
    assert.deepEqual(ring, []);
    assert.equal(state.calibrationOffsetNs, null);
    assert.equal(state.noMatchSince, null);
    assert.equal(state.lastDecision.matched, false);
    assert.equal(state.lastDecision.suppressionReason, 'reset');
});
