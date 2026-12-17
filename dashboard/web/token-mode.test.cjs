'use strict';

// In AUTH_MODE=token every request the page makes must carry the token:
// fetch() through dashAuth.fetch (Authorization: Bearer), and the loads that
// cannot set headers (EventSource, WebSocket, <video src>) through
// dashAuth.streamUrl (?access_token=). A plain <img src> or bare fetch to a
// protected route fails with 401 once a token is required.

const assert = require('node:assert/strict');
const fs = require('node:fs');
const test = require('node:test');

const monitor = fs.readFileSync(require.resolve('./monitor.html'), 'utf8');

test('the MSE WebSocket carries the token', () => {
    const start = monitor.indexOf('const wsPath = `/webrtc/api/ws');
    assert.ok(start >= 0, 'MSE WebSocket path not found');
    const block = monitor.slice(start, monitor.indexOf('mseWS = new WebSocket(url)', start));
    assert.match(block, /window\.dashAuth\.streamUrl\(wsPath\)/);
});

test('the camera still is loaded by an authenticated fetch, not <img src>', () => {
    assert.doesNotMatch(monitor, /src="\/zones\/baseline\.jpg/);
    assert.doesNotMatch(monitor, /\.src\s*=\s*'\/zones\/baseline\.jpg/);
    const start = monitor.indexOf('function zonesLoadBaseline');
    assert.ok(start >= 0);
    const fn = monitor.slice(start, monitor.indexOf('\n        }\n', start));
    assert.match(fn, /_zonesFetch\('\/zones\/baseline\.jpg'/);
    assert.match(fn, /URL\.createObjectURL\(blob\)/);
});

test('no protected route is fetched without the auth helper', () => {
    const bare = [...monitor.matchAll(/(?<![.\w])fetch\(\s*'([^']+)'/g)].map(m => m[1]);
    assert.deepEqual(bare, [], `bare fetch() calls: ${bare.join(', ')}`);
});

test('streams start only after sign-in is resolved', () => {
    const start = monitor.indexOf("window.addEventListener('DOMContentLoaded'");
    const block = monitor.slice(start, start + 1500);
    assert.match(block, /window\.dashAuth\.whenReady\(\)/);
    assert.match(block, /authReady\.then\(\(\) => \{[\s\S]*connectLive\(\);[\s\S]*zonesLoadBaseline\(''\);/);
});
