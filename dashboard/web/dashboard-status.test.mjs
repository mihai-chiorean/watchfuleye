import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import test from 'node:test';

const require = createRequire(import.meta.url);
const status = require('./dashboard-status.js');

function healthResult(overrides = {}, httpStatus = 200) {
    return {
        reachable: true,
        httpStatus,
        payload: {
            status: 'ready',
            expected_streams: 1,
            recent_streams: 1,
            stale_streams: [],
            scene_validity: { level: 'valid' },
            ...overrides,
        },
    };
}

function deferred() {
    let resolve;
    const promise = new Promise((value) => { resolve = value; });
    return { promise, resolve };
}

test('ready health with a valid scene is ready', () => {
    assert.equal(status.detectorHealth(healthResult()).code, 'ready');
});

test('suspect or invalid scene asks for a scene check without claiming an outage', () => {
    for (const level of ['suspect', 'invalid']) {
        const result = status.detectorHealth(healthResult({
            status: 'degraded',
            scene_validity: { level },
        }));
        assert.equal(result.code, 'scene_check_needed');
        assert.equal(result.visual, 'checking');
    }
});

test('stale frames and health 503 mean the detector is not processing', () => {
    assert.equal(status.detectorHealth(healthResult({
        status: 'degraded',
        recent_streams: 0,
        stale_streams: ['camera'],
    }, 503)).code, 'not_processing');
    assert.equal(status.detectorHealth(healthResult({
        recent_streams: 0,
        stale_streams: ['camera'],
    })).code, 'not_processing');
});

test('unreachable detector is not processing', () => {
    assert.equal(status.detectorHealth({ reachable: false }).code, 'not_processing');
});

test('malformed and contradictory health never become ready', () => {
    assert.equal(status.detectorHealth({ reachable: true, httpStatus: 200, payload: {} }).code, 'unknown');
    assert.equal(status.detectorHealth({
        reachable: true,
        payload: healthResult().payload,
    }).code, 'unknown');
    assert.equal(status.detectorHealth(healthResult({ status: 'degraded' })).code, 'unknown');
    assert.equal(status.detectorHealth(healthResult({}, 401)).code, 'unknown');
});

test('authoritative health renders while optional metrics remain unresolved', async () => {
    const pendingMetrics = deferred();
    const rendered = { health: [], metrics: [] };
    const coordinator = status.createRefreshCoordinator({ deadlineMs: 60_000 });
    const refresh = status.runRefresh(coordinator, {
        loadHealth: async () => healthResult(),
        loadMetrics: () => pendingMetrics.promise,
        renderHealth: value => rendered.health.push(value),
        renderMetrics: value => rendered.metrics.push(value),
    });

    assert.equal(await refresh.health, true);
    assert.equal(rendered.health.length, 1);
    assert.deepEqual(rendered.metrics, []);
    coordinator.cancel();
});

test('new generation suppresses every late result from the previous refresh', async () => {
    const oldHealth = deferred();
    const oldMetrics = deferred();
    const rendered = [];
    const coordinator = status.createRefreshCoordinator({ deadlineMs: 60_000 });

    const first = status.runRefresh(coordinator, {
        loadHealth: () => oldHealth.promise,
        loadMetrics: () => oldMetrics.promise,
        renderHealth: () => rendered.push('old-health'),
        renderMetrics: () => rendered.push('old-metrics'),
    });
    await Promise.resolve();

    const second = status.runRefresh(coordinator, {
        loadHealth: async () => 'new-health',
        loadMetrics: async () => 'new-metrics',
        renderHealth: () => rendered.push('new-health'),
        renderMetrics: () => rendered.push('new-metrics'),
    });
    assert.equal(first.cycle.signal.aborted, true);
    assert.equal(first.cycle.signal.reason, 'superseded');
    await second.completion;

    oldHealth.resolve('late-health');
    oldMetrics.resolve('late-metrics');
    await first.completion;
    assert.deepEqual(rendered.sort(), ['new-health', 'new-metrics']);
});

test('refresh deadline aborts a still-current generation', () => {
    let deadline;
    let deadlineRenders = 0;
    const coordinator = status.createRefreshCoordinator({
        deadlineMs: 4000,
        setTimer: callback => {
            deadline = callback;
            return 1;
        },
        clearTimer: () => {},
    });
    const cycle = coordinator.start(() => { deadlineRenders += 1; });
    assert.equal(cycle.isCurrent(), true);
    deadline();
    assert.equal(cycle.signal.aborted, true);
    assert.equal(cycle.signal.reason, 'deadline');
    assert.equal(cycle.isCurrent(), false);
    assert.equal(deadlineRenders, 1);
});

test('metrics deadline cannot overwrite health that already rendered ready', async () => {
    let deadline;
    const pendingMetrics = deferred();
    const view = { detector: 'checking', metrics: 'old' };
    const coordinator = status.createRefreshCoordinator({
        deadlineMs: 4000,
        setTimer: callback => {
            deadline = callback;
            return 1;
        },
        clearTimer: () => {},
    });
    const refresh = status.runRefresh(coordinator, {
        loadHealth: async () => 'health',
        loadMetrics: () => pendingMetrics.promise,
        renderHealth: () => { view.detector = 'ready'; },
        renderMetrics: () => { view.metrics = 'fresh'; },
        renderDeadline: pending => {
            if (pending.health) view.detector = 'not-processing';
            if (pending.metrics) view.metrics = 'unavailable';
        },
    });
    await refresh.health;
    deadline();
    assert.deepEqual(view, { detector: 'ready', metrics: 'unavailable' });
    pendingMetrics.resolve('late-metrics');
    await refresh.completion;
});


test('the displayed detector stack matches the shipped nvinfer config', () => {
    const config = readFileSync(new URL('../../detector/nvinfer_config.txt', import.meta.url), 'utf8');
    const stack = status.detectorStack;
    assert.match(config, new RegExp(stack.model));
    assert.equal(Number(config.match(/^num-detected-classes=(\d+)/m)[1]), stack.classCount);
    assert.match(config, new RegExp(`^infer-dims=3;${stack.inputPixels};${stack.inputPixels}$`, 'm'));
    const tracker = readFileSync(new URL('../../detector/tracker_config.yml', import.meta.url), 'utf8');
    assert.match(tracker, new RegExp(stack.tracker));
    assert.equal(status.detectorStackLabel(), 'YOLO26 · 11 classes @ 1280 · NvDCF tracking');
});
