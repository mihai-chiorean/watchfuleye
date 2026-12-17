'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const policy = require('./live-overlay-policy.js');

const monitor = fs.readFileSync(require.resolve('./monitor.html'), 'utf8');

function monitorSection(startMarker, endMarker) {
    const start = monitor.indexOf(startMarker);
    const end = monitor.indexOf(endMarker, start + startMarker.length);
    assert.ok(start >= 0, `missing monitor start marker: ${startMarker}`);
    assert.ok(end > start, `missing monitor end marker: ${endMarker}`);
    return monitor.slice(start, end).trim();
}

const runtimeFunctions = [
    monitorSection('function _drainMseQueue()', 'function _mseBufferedRanges()'),
    monitorSection('function _mseBufferedRanges()', '// Apply one policy decision.'),
    monitorSection('function _mseCatchUp()', 'function _onMseUpdateEnd()'),
    monitorSection('function _onMseUpdateEnd()', '// Build codec-offer list'),
    monitorSection('function clearCanaryCanvas()', 'function resetOverlaySession('),
    monitorSection('function resetOverlaySession(', 'function updateOverlayBanner()'),
    monitorSection('function updateOverlayBanner()', 'function captureOverlayVideoDiagnostics('),
    monitorSection('function captureOverlayVideoDiagnostics(', 'function _formatSignedMs('),
    monitorSection('function renderV1CanaryFrame(', 'function onVideoFrame('),
    monitorSection('function onVideoFrame(', '// RAF fallback:'),
    monitorSection('function renderOverlayRAF()', '// Shared bbox drawing'),
].join('\n\n');

function bufferedRanges(ranges) {
    return {
        get length() { return ranges.length; },
        start(index) { return ranges[index].start; },
        end(index) { return ranges[index].end; },
    };
}

function createHarness() {
    const counters = { clear: 0, draw: 0, scheduledVideo: 0, scheduledRaf: 0 };
    const canvasContext = {
        clearRect() { counters.clear++; },
    };
    const canvas = {
        width: 1920,
        height: 1080,
        getContext() { return canvasContext; },
    };
    const video = {
        videoWidth: 1920,
        videoHeight: 1080,
        currentTime: 0,
        playbackRate: 1,
        requestVideoFrameCallback() { counters.scheduledVideo++; },
    };
    const bannerClasses = new Set();
    const banner = {
        textContent: '',
        classList: {
            toggle(name, enabled) {
                if (enabled) bannerClasses.add(name);
                else bannerClasses.delete(name);
            },
        },
    };
    const elements = {
        'webrtc-video': video,
        'detection-overlay': canvas,
        'webrtc-status-banner': banner,
    };
    const context = vm.createContext({
        policy,
        document: { getElementById(id) { return elements[id] || null; } },
        performance: { now: () => 1_000 },
        console: { log() {}, warn() {}, error() {} },
        log() {},
        drawDetections() { counters.draw++; },
        requestAnimationFrame() { counters.scheduledRaf++; },
    });

    vm.runInContext(`
        const overlayPolicy = policy;
        const overlayMode = 'v1-canary';
        const liveTransport = 'mse';
        let mseSourceBuffer = null;
        let mseQueue = [];
        let mseCatchingUp = false;
        let mseLastDecision = null;
        const detectionRing = [];
        const overlayCanaryState = overlayPolicy.createV1CanaryState(detectionRing);
        let latestDetection = null;
        let ptsMediaOffsetNs = null;
        let _noDrawSince = null;
        let _prevRingPtsNs = null;
        let debugDrawCount = 0;
        const RECAL_NO_DRAW_MS = 5_000;
        let legacyOverlayDiagnostic = {
            selected: null,
            signedResidualNs: null,
            absoluteResidualNs: null,
            budgetNs: null,
            suppressionReason: 'none',
        };
        const overlayVideoDiagnostic = {
            mediaTimeSeconds: null,
            currentTimeSeconds: null,
            liveEdgeLagSeconds: null,
            playbackRate: null,
            decisionLagSeconds: null,
        };

        ${runtimeFunctions}

        globalThis.monitorHooks = {
            push(entry) {
                detectionRing.push(entry);
                latestDetection = entry;
            },
            replaceRing(entries) {
                detectionRing.length = 0;
                for (const entry of entries) detectionRing.push(entry);
                latestDetection = entries.length ? entries[entries.length - 1] : null;
            },
            setCalibration(offsetNs) { overlayCanaryState.calibrationOffsetNs = offsetNs; },
            setVideo(currentTime, playbackRate) {
                document.getElementById('webrtc-video').currentTime = currentTime;
                document.getElementById('webrtc-video').playbackRate = playbackRate;
            },
            setMse(sourceBuffer, queue) {
                mseSourceBuffer = sourceBuffer;
                mseQueue = queue;
            },
            frame(mediaTime) { onVideoFrame(0, { mediaTime }); },
            raf() { renderOverlayRAF(); },
            reset(reason) { resetOverlaySession(reason); },
            catchUp() { _mseCatchUp(); },
            updateEnd() { _onMseUpdateEnd(); },
            banner() { updateOverlayBanner(); },
            snapshot() {
                return JSON.parse(JSON.stringify({
                    ringLength: detectionRing.length,
                    calibrationOffsetNs: overlayCanaryState.calibrationOffsetNs,
                    decision: overlayCanaryState.lastDecision,
                    video: overlayVideoDiagnostic,
                    mseQueueLength: mseQueue.length,
                    mseCatchingUp,
                    mseLastDecision,
                }));
            },
        };
    `, context, { filename: 'monitor-overlay-runtime.js' });

    return {
        hooks: context.monitorHooks,
        counters,
        video,
        banner,
        bannerClasses,
    };
}

function detectionFrame(frameNum, ptsNs, detections) {
    return {
        schema: 'swift-edge-vision.detection-frame/v1',
        frameNum,
        ptsNs,
        rtpTimestamp90k: Math.round(ptsNs * 90 / 1_000_000),
        timestampMs: 1_788_000_000_000 + frameNum,
        detections,
    };
}

test('stable 500 ms playout delay can yield zero residual but shadow draws no boxes', () => {
    const harness = createHarness();
    const ranges = [{ start: 5, end: 10 }];
    harness.hooks.setMse({ updating: false, buffered: bufferedRanges(ranges) }, []);
    harness.hooks.setVideo(9.5, 1);
    harness.hooks.catchUp();
    harness.hooks.push(detectionFrame(1, 10_000_000_000, [{ classId: 3 }]));

    harness.hooks.frame(9.5); // establishes a +500 ms calibration; remains blank
    ranges[0].end = 10.05;
    harness.hooks.setVideo(9.55, 1);
    harness.hooks.catchUp();
    harness.hooks.push(detectionFrame(2, 10_050_000_000, [{ classId: 3 }]));
    harness.hooks.frame(9.55);

    const snapshot = harness.hooks.snapshot();
    assert.equal(snapshot.calibrationOffsetNs, 500_000_000);
    assert.equal(snapshot.decision.matched, true);
    assert.equal(snapshot.decision.signedResidualNs, 0);
    assert.equal(snapshot.video.mediaTimeSeconds, 9.55);
    assert.equal(snapshot.video.currentTimeSeconds, 9.55);
    assert.ok(Math.abs(snapshot.video.liveEdgeLagSeconds - 0.5) < 1e-12);
    assert.ok(Math.abs(snapshot.video.decisionLagSeconds - 0.5) < 1e-12);
    assert.ok(Math.abs(snapshot.video.playbackRate - 1.4) < 1e-12);
    assert.equal(harness.counters.draw, 0);
    assert.equal(harness.counters.clear, 2);
});

test('matched nonempty and empty shadow decisions both keep the canvas clear', () => {
    const harness = createHarness();
    const ranges = [{ start: 5, end: 10.1 }];
    harness.hooks.setMse({ updating: false, buffered: bufferedRanges(ranges) }, []);
    harness.hooks.setCalibration(500_000_000);
    harness.hooks.setVideo(9.6, 1);

    harness.hooks.replaceRing([detectionFrame(3, 10_100_000_000, [{ classId: 3 }])]);
    harness.hooks.frame(9.6);
    assert.equal(harness.hooks.snapshot().decision.matched, true);
    assert.equal(harness.counters.draw, 0);

    harness.hooks.replaceRing([detectionFrame(4, 10_100_000_000, [])]);
    harness.hooks.frame(9.6);
    const emptySnapshot = harness.hooks.snapshot();
    assert.equal(emptySnapshot.decision.matched, true);
    assert.equal(emptySnapshot.decision.selected.detections.length, 0);
    assert.equal(harness.counters.draw, 0);
    assert.equal(harness.counters.clear, 2);
});

test('shadow reconnect reset clears evidence and no-RVFC remains blank', () => {
    const harness = createHarness();
    harness.hooks.setCalibration(123);
    harness.hooks.push(detectionFrame(5, 1_000, [{ classId: 3 }]));
    harness.hooks.reset('video_reconnect');

    let snapshot = harness.hooks.snapshot();
    assert.equal(snapshot.ringLength, 0);
    assert.equal(snapshot.calibrationOffsetNs, null);
    assert.equal(snapshot.decision.suppressionReason, 'reset');

    harness.hooks.raf();
    snapshot = harness.hooks.snapshot();
    assert.equal(snapshot.decision.suppressionReason, 'no_rvfc');
    assert.equal(harness.counters.draw, 0);
    assert.equal(harness.counters.scheduledRaf, 0);
});

test('MSE updateend runs remove maintenance before draining the next append', () => {
    const harness = createHarness();
    const events = [];
    const ranges = [{ start: 0, end: 12 }];
    const sourceBuffer = {
        updating: false,
        buffered: bufferedRanges(ranges),
        remove(start, end) {
            events.push(['remove', start, end]);
            this.updating = true;
        },
        appendBuffer(value) {
            events.push(['append', value]);
            this.updating = true;
        },
    };
    harness.hooks.setVideo(11.9, 1);
    harness.hooks.setMse(sourceBuffer, ['next-fragment']);

    harness.hooks.updateEnd();
    assert.deepEqual(events, [['remove', 0, 7]]);
    assert.equal(harness.hooks.snapshot().mseQueueLength, 1);

    ranges[0].start = 7;
    sourceBuffer.updating = false;
    harness.hooks.updateEnd();
    assert.deepEqual(events, [
        ['remove', 0, 7],
        ['append', 'next-fragment'],
    ]);
    const snapshot = harness.hooks.snapshot();
    assert.equal(snapshot.mseQueueLength, 0);
    assert.ok(Math.abs(snapshot.video.decisionLagSeconds - 0.1) < 1e-12);
});

test('shadow banner is visibly degraded and names boxes-off evidence mode', () => {
    const harness = createHarness();
    harness.hooks.banner();
    assert.match(harness.banner.textContent, /DEGRADED — v1 PTS heuristic shadow \(boxes off\)/);
    assert.equal(harness.bannerClasses.has('overlay-canary-degraded'), true);
});
