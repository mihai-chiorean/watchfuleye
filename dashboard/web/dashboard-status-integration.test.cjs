'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const test = require('node:test');

const monitor = fs.readFileSync(require.resolve('./monitor.html'), 'utf8');

test('monitor loads the dashboard status rules before its inline runtime', () => {
    assert.match(monitor, /<script src="\/dashboard-status\.js"><\/script>/);
});

test('detector health and metrics have separate responsibilities', () => {
    const start = monitor.indexOf('async function fetchDetectorHealth');
    const end = monitor.indexOf('function renderRefreshDeadline', start);
    assert.ok(start >= 0 && end > start);
    const detectorCode = monitor.slice(start, end);
    assert.match(detectorCode, /getDetectorUrl\('\/healthz'\)/);
    assert.match(detectorCode, /dashboardStatus\.detectorHealth\(healthResult\)/);
    assert.match(detectorCode, /latencyIndicator\.className = `status-indicator \$\{data \? 'online' : 'offline'\}`/);
    assert.match(detectorCode, /if \(detectionCounters > 0\)/);
});

test('top status follows detector readiness', () => {
    const start = monitor.indexOf('function refreshAll');
    const end = monitor.indexOf("log('Monitor started'", start);
    assert.ok(start >= 0 && end > start);
    const refreshCode = monitor.slice(start, end);
    assert.match(refreshCode, /dashboardStatus\.runRefresh/);
    assert.match(refreshCode, /loadHealth: signal => fetchDetectorHealth\(signal\)/);
    assert.match(refreshCode, /loadMetrics: signal => fetchServiceText\(getDetectorUrl\('\/metrics'\), signal\)/);
    assert.match(refreshCode, /renderDeadline: renderRefreshDeadline/);
    assert.match(refreshCode, /return refresh\.health/);
    assert.doesNotMatch(refreshCode, /gpuOnline|All Services Online|Partial/);
});

test('the dashboard has no GPU card: no GPU telemetry service ships with the stack', () => {
    assert.doesNotMatch(monitor, />GPU Stats<|getGpuUrl|\/gpu\//);
});

test('protected proxy checks use auth fetch and logs never interpolate HTML', () => {
    assert.match(monitor, /function dashboardFetch[\s\S]*window\.dashAuth\.fetch/);
    assert.match(monitor, /dashboardFetch\(getDetectorUrl\('\/healthz'\), \{ signal \}\)/);
    assert.match(monitor, /document\.createTextNode\(`/);
    const logStart = monitor.indexOf('function log');
    const logEnd = monitor.indexOf('function dashboardFetch', logStart);
    assert.doesNotMatch(monitor.slice(logStart, logEnd), /innerHTML/);
});

test('the Latency card reads the inference histogram, not preprocess', () => {
    const start = monitor.indexOf('function renderDetectorMetrics');
    const end = monitor.indexOf('function renderRefreshDeadline', start);
    assert.ok(start >= 0 && end > start);
    const code = monitor.slice(start, end);
    assert.match(code, /deepstream_inference_latency_ms_sum/);
    assert.match(code, /deepstream_inference_latency_ms_count/);
    assert.doesNotMatch(code, /preprocess_latency/);
});

test('the dashboard no longer carries stale product, model, or host claims', () => {
    assert.doesNotMatch(monitor, /Swift Vision Monitor|YOLO11|pure Swift/i);
    assert.doesNotMatch(monitor, /<your-device>|device-input|updateDevice/);
    assert.doesNotMatch(monitor, /check go2rtc-relay on the Jetson|\/webrtc\/api\/whep/);
});

test('the legacy VLM verdict detail and prompt modal stay removed', () => {
    for (const dead of ['renderEventDetail(', 'openEventModal', 'renderSpatialSvg', 'event-modal', 'vlm-verdict-block', 'yolo-stamp']) {
        assert.ok(!monitor.includes(dead), `${dead} is dead code and should not return`);
    }
});

test('every script the dashboard loads ships next to monitor.html', () => {
    const path = require('node:path');
    const root = path.dirname(require.resolve('./monitor.html'));
    const wanted = new Set();
    for (const m of monitor.matchAll(/<script[^>]*\ssrc="\/([A-Za-z0-9_.-]+\.js)"/g)) wanted.add(m[1]);
    for (const file of [...wanted]) {
        const text = fs.readFileSync(path.join(root, file), 'utf8');
        for (const m of text.matchAll(/from\s+'\.\/([A-Za-z0-9_.-]+\.js)'/g)) wanted.add(m[1]);
    }
    assert.ok(wanted.has('debug-panel.js') && wanted.has('dashboard-auth.js'));
    for (const file of wanted) {
        assert.ok(fs.existsSync(path.join(root, file)), `${file} must exist next to monitor.html`);
        assert.doesNotMatch(file, /\.test\./);
    }
});
