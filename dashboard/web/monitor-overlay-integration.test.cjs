'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');

const monitor = fs.readFileSync(require.resolve('./monitor.html'), 'utf8');

test('all real inline monitor scripts compile after comments and src scripts are excluded', () => {
    const withoutComments = monitor.replace(/<!--[\s\S]*?-->/g, '');
    const scriptPattern = /<script\b([^>]*)>([\s\S]*?)<\/script>/gi;
    const inlineScripts = [];
    for (const match of withoutComments.matchAll(scriptPattern)) {
        if (!/\bsrc\s*=/.test(match[1])) inlineScripts.push(match[2]);
    }

    assert.equal(inlineScripts.length, 1);
    inlineScripts.forEach((source, index) => {
        assert.doesNotThrow(() => new vm.Script(source, {
            filename: `monitor-inline-${index}.js`,
        }));
    });
});

test('monitor loads the policy module and keeps legacy as the default rollback', () => {
    assert.match(monitor, /<script src="\/live-overlay-policy\.js"><\/script>/);
    assert.match(monitor, /_hashParams\.get\('overlay'\) === 'v1-canary'[\s\S]*: 'legacy';/);
    assert.match(monitor, /overlayMode === 'legacy'[\s\S]*requestAnimationFrame\(renderOverlayRAF\)/);
    assert.match(monitor, /else if \(latestDetection\)[\s\S]*drawEntry = latestDetection;/);
});

test('MSE updateend performs maintenance before the next serialized append', () => {
    assert.match(monitor, /function _onMseUpdateEnd\(\) \{\s*_mseCatchUp\(\);\s*_drainMseQueue\(\);\s*\}/);
    assert.match(monitor, /addEventListener\('updateend', _onMseUpdateEnd\)/);
    assert.match(monitor, /if \(!mseSourceBuffer \|\| mseSourceBuffer\.updating\) return;/);
    assert.match(monitor, /mseSourceBuffer\.remove\(decision\.remove\.start, decision\.remove\.end\)/);
});

test('v1 canary has no latest fallback and preserves complete ring entries', () => {
    const canaryStart = monitor.indexOf('function renderV1CanaryFrame');
    const canaryEnd = monitor.indexOf('function onVideoFrame', canaryStart);
    assert.ok(canaryStart >= 0 && canaryEnd > canaryStart);
    const canaryBody = monitor.slice(canaryStart, canaryEnd);
    assert.equal(canaryBody.includes('latestDetection'), false);
    assert.match(canaryBody, /selectV1CanaryFrame/);
    assert.equal(canaryBody.includes('drawDetections'), false);
    assert.match(canaryBody, /Shadow-only evidence/);
    assert.match(monitor, /detectionRing\.push\(msg\);/);
    assert.doesNotMatch(monitor, /detectionRing\.push\(\{\s*ptsNs:/);
});

test('v1 canary clears state at every required continuity boundary', () => {
    for (const reason of [
        'video_reconnect',
        'sse_reconnect',
        'visibility_restore',
        'pts_discontinuity',
    ]) {
        assert.match(monitor, new RegExp(`resetOverlaySession\\('${reason}'\\)`));
    }
    assert.match(monitor, /resetV1CanaryState\(overlayCanaryState\)/);
});

test('overlay diagnostics label heuristic decisions and clock-dependent age', () => {
    assert.match(monitor, />overlay mode</);
    assert.match(monitor, />timestampMs age \(clock-dependent\)</);
    assert.match(monitor, /heuristic would-match \(boxes off\)/);
    assert.match(monitor, /heuristic residual signed \/ abs/);
    assert.match(monitor, /zero may reflect stable playout delay; not identity evidence/);
    assert.match(monitor, /frameNum=\$\{selected\.frameNum/);
    assert.match(monitor, /suppressionReason/);
    assert.doesNotMatch(
        monitor.slice(
            monitor.indexOf('<div id="debug-panel">'),
            monitor.indexOf('</div>\n\n    <div class="container">'),
        ),
        /synchronized/i,
    );
});
