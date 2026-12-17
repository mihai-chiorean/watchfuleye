/**
 * dashboard-auth.js — token sign-in and live events feed for monitor.html.
 *
 * Responsibilities:
 *   1. Mode detection via GET /whoami: {"auth":"none"} means the dashboard
 *      runs without auth and no sign-in is shown; {"auth":"token"} or a 401
 *      means a shared dashboard token (DASHBOARD_TOKEN on the server) is needed.
 *   2. Token prompt: the token is checked against /whoami/check and kept in this
 *      browser's localStorage until "Sign out".
 *   3. Authenticated fetch wrapper: Authorization: Bearer for REST calls,
 *      ?access_token= for EventSource/WebSocket streams (which cannot set
 *      headers; the server accepts the query parameter on GET only).
 *   4. Events SSE feed — subscribes to /api/events/stream, renders a live
 *      scrolling panel (newest-first, deduped by event_id, client-side filter).
 *
 * Self-test:
 *   In browser DevTools: dashAuth.runSelfTest()
 *   This exercises the JSON parser against fixture events without a live backend.
 */

import { eventPhrase } from './event-phrasing.js';

const TOKEN_STORAGE_KEY = 'sev-dashboard-token';

// ---------------------------------------------------------------------------
// Module-level state
// ---------------------------------------------------------------------------

let _authMode     = null;       // "none" | "token" once /whoami answered
let _token        = null;       // shared dashboard token, or null
let _authReady    = false;      // resolved once we know auth state (signed in or skipped)
let _authReadyResolve = null;
const _authReadyPromise = new Promise(r => { _authReadyResolve = r; });

// Events feed state
let _eventsES          = null;  // current EventSource handle
let _eventsMap         = new Map(); // event_id → event object (dedup)
let _eventsFilter      = '';    // client-side stream_id substring filter
let _eventsConnected   = false;

// ---------------------------------------------------------------------------
// DOM helpers (called after DOMContentLoaded)
// ---------------------------------------------------------------------------

function _el(id) { return document.getElementById(id); }

function _setAuthPanelVisible(v) {
    const p = _el('auth-panel');
    if (p) p.style.display = v ? 'flex' : 'none';
    if (v) {
        const input = _el('auth-token-input');
        if (input) input.focus();
    }
}

function _setSignedIn(v) {
    const badge = _el('auth-user-badge');
    if (badge) {
        badge.textContent = 'Token';
        badge.style.display = v ? 'inline-flex' : 'none';
    }
    const btn = _el('auth-signout-btn');
    if (btn) btn.style.display = v ? 'inline-flex' : 'none';
}

function _storedToken() {
    try { return window.localStorage.getItem(TOKEN_STORAGE_KEY); } catch (_) { return null; }
}

function _storeToken(token) {
    try {
        if (token) window.localStorage.setItem(TOKEN_STORAGE_KEY, token);
        else window.localStorage.removeItem(TOKEN_STORAGE_KEY);
    } catch (_) { /* storage disabled: the token lasts for this page only */ }
}

// ---------------------------------------------------------------------------
// /whoami — mode detection and token check
// ---------------------------------------------------------------------------

/**
 * whoami() — resolves to {status, auth}. status is the HTTP status (0 on a
 * network error); auth is "none" or "token" when the server answered 200.
 */
async function whoami() {
    try {
        const resp = await fetch('/whoami', { credentials: 'omit', cache: 'no-store' });
        const data = resp.ok ? await resp.json().catch(() => ({})) : {};
        return { status: resp.status, auth: data.auth || null };
    } catch (_) {
        return { status: 0, auth: null };
    }
}

/**
 * checkToken(token) — resolves to the HTTP status of the protected
 * /whoami/check route: 204 when the token is accepted, 401 when it is not,
 * 0 on a network error.
 */
async function checkToken(token) {
    try {
        const resp = await fetch('/whoami/check', {
            credentials: 'omit',
            cache: 'no-store',
            headers: { Authorization: `Bearer ${token}` },
        });
        return resp.status;
    } catch (_) {
        return 0;
    }
}

// ---------------------------------------------------------------------------
// Authenticated fetch wrapper
// ---------------------------------------------------------------------------

/**
 * authFetch(url, options?) — drop-in for fetch() that adds the Bearer token
 * when we have one. On 401 it forgets the token, shows the sign-in panel and
 * throws.
 */
async function authFetch(url, options = {}) {
    await _authReadyPromise;
    const opts = { ...options };
    if (_token) {
        opts.headers = { ...(opts.headers || {}), Authorization: `Bearer ${_token}` };
    }
    const resp = await fetch(url, opts);
    if (resp.status === 401 && _authMode !== 'none') {
        _signOut();
        throw new Error('authentication required');
    }
    return resp;
}

/**
 * buildStreamUrl(path) — appends ?access_token=<token> for EventSource and
 * WebSocket streams that cannot set an Authorization header. Returns the plain
 * path when there is no token.
 */
function buildStreamUrl(path) {
    if (!_token) return path;
    const sep = path.includes('?') ? '&' : '?';
    return `${path}${sep}access_token=${encodeURIComponent(_token)}`;
}

// ---------------------------------------------------------------------------
// Sign-in / sign-out
// ---------------------------------------------------------------------------

function _signedIn(token) {
    _token = token;
    _setAuthPanelVisible(false);
    _setSignedIn(true);
    if (!_authReady) {
        _authReady = true;
        _authReadyResolve();
    }
    _connectEventsSSE();
}

function _signOut() {
    _token = null;
    _storeToken(null);
    _setSignedIn(false);
    _disconnectEventsSSE();
    _setAuthPanelVisible(true);
}

function _wireSignIn() {
    const form = _el('auth-token-form');
    const input = _el('auth-token-input');
    const errEl = _el('auth-error');
    if (form && input) {
        form.addEventListener('submit', async (ev) => {
            ev.preventDefault();
            const token = input.value.trim();
            if (!token) return;
            const button = form.querySelector('button[type=submit]');
            if (button) button.disabled = true;
            if (errEl) errEl.textContent = '';
            const status = await checkToken(token);
            if (button) button.disabled = false;
            if (status === 204) {
                input.value = '';
                _storeToken(token);
                _signedIn(token);
            } else if (errEl) {
                errEl.textContent = status === 401
                    ? 'That token was not accepted.'
                    : 'The dashboard server did not answer.';
            }
        });
    }
    const signOut = _el('auth-signout-btn');
    if (signOut) signOut.addEventListener('click', _signOut);
}

// ---------------------------------------------------------------------------
// Events SSE feed — /api/events/stream
// ---------------------------------------------------------------------------

/**
 * Event shape from the notifier:
 *   { event_id, kind, stream_id, metadata:{}, at:"<RFC3339Nano>",
 *     ema, raw, sequence, config_rev }
 *
 * kind values: "present" | "absent" | "gone"
 */

function _disconnectEventsSSE() {
    if (_eventsES) {
        _eventsES.close();
        _eventsES = null;
    }
    _eventsConnected = false;
    _updateEventsStatus(false);
}

function _connectEventsSSE() {
    _disconnectEventsSSE();

    const url = buildStreamUrl('/api/events/stream');
    console.info('[events] connecting to', url.replace(/access_token=[^&]+/, 'access_token=<redacted>'));

    const es = new EventSource(url);
    _eventsES = es;

    es.onopen = () => {
        _eventsConnected = true;
        _updateEventsStatus(true);
        console.info('[events] SSE connected');
    };

    es.onmessage = (ev) => {
        _handleEventMessage(ev.data);
    };

    es.onerror = () => {
        _eventsConnected = false;
        _updateEventsStatus(false);
        console.warn('[events] SSE error — browser will auto-reconnect');
    };
}

function _handleEventMessage(raw) {
    let evt;
    try {
        evt = JSON.parse(raw);
    } catch (e) {
        console.warn('[events] JSON parse error:', e, raw.slice(0, 200));
        return;
    }

    if (!evt.event_id) {
        console.warn('[events] message missing event_id, skipping');
        return;
    }

    // Dedup: newer event with same ID wins (sequence may update)
    _eventsMap.set(evt.event_id, evt);

    // Trim map to 500 most recent by insertion order
    if (_eventsMap.size > 500) {
        const first = _eventsMap.keys().next().value;
        _eventsMap.delete(first);
    }

    _renderEventFeed();
}

// ---------------------------------------------------------------------------
// Human-readable labels from event data (product-agnostic)
// ---------------------------------------------------------------------------

/**
 * Derive a human label from stream_id and metadata.
 * stream_id is expected to be "camera/zone/object_class" or similar.
 * Falls back gracefully when parts are missing.
 */
// Parse a notifier StreamID key RIGHT-anchored so it's immune to the tenancy
// prefix. Canonical key is tenant/site/camera/zone/object_class/track (6 fields,
// v0.2.1+); also tolerates the legacy 4-field camera/zone/object_class/track.
// Trailing track is empty for zone-level streams.
function _streamFields(streamId) {
    const p = (streamId || '').split('/');
    // Legacy bare "camera/zone/object" (3 non-empty segments, no track slot):
    // shift so object_class still resolves to the last segment. Canonical
    // String()/Key() forms carry the trailing track slot and are unaffected.
    const nonEmpty = p.filter(s => s !== '').length;
    if (p.length === 3 && nonEmpty === 3) {
        return { track: '', objectClass: p[2], zone: p[1], camera: p[0], asset: '', org: '' };
    }
    const at = (i) => p[p.length - i] || '';
    return { track: at(1), objectClass: at(2), zone: at(3), camera: at(4), asset: at(5), org: at(6) };
}

function _streamLabel(streamId, metadata) {
    if (!streamId) return 'unknown';
    // Prefer explicit object_class from metadata, else the object_class segment.
    const objClass = metadata?.object_class || metadata?.class || _streamFields(streamId).objectClass;
    return objClass ? objClass.replace(/_/g, ' ') : streamId;
}

function _cameraLabel(streamId) {
    return _streamFields(streamId).camera;
}

function _zoneLabel(streamId) {
    return _streamFields(streamId).zone;
}

// ---------------------------------------------------------------------------
// Relative timestamp
// ---------------------------------------------------------------------------

function _relativeTime(isoStr) {
    if (!isoStr) return '';
    const d = new Date(isoStr);
    if (isNaN(d)) return isoStr;
    const deltaSec = (Date.now() - d.getTime()) / 1000;
    if (deltaSec < 5)    return 'just now';
    if (deltaSec < 60)   return Math.round(deltaSec) + 's ago';
    if (deltaSec < 3600) return Math.round(deltaSec / 60) + 'm ago';
    if (deltaSec < 86400) return Math.round(deltaSec / 3600) + 'h ago';
    return d.toLocaleDateString();
}

// ---------------------------------------------------------------------------
// Filter helpers
// ---------------------------------------------------------------------------

function _matchesFilter(evt) {
    if (!_eventsFilter) return true;
    const f = _eventsFilter.toLowerCase();
    return (
        (evt.stream_id || '').toLowerCase().includes(f) ||
        (evt.kind || '').toLowerCase().includes(f) ||
        Object.values(evt.metadata || {}).some(v =>
            String(v).toLowerCase().includes(f)
        )
    );
}

// ---------------------------------------------------------------------------
// Render
// ---------------------------------------------------------------------------

function _kindMeta(kind) {
    switch (kind) {
        case 'present': return { cls: 'ef-kind-present', symbol: 'P', label: 'present', itemMod: 'present' };
        case 'absent':  return { cls: 'ef-kind-absent',  symbol: 'A', label: 'absent',  itemMod: 'absent'  };
        case 'gone':    return { cls: 'ef-kind-gone',    symbol: 'G', label: 'gone',    itemMod: 'gone'    };
        default:        return { cls: 'ef-kind-unknown', symbol: '?', label: kind || '?', itemMod: 'unknown' };
    }
}

// Badge + border metadata resolved from the phrase CATEGORY, honoring the
// mapper's alert-precedence contract: alert-class events (tamper / person_at_bike)
// style distinctly instead of inheriting the underlying present/absent kind.
// Plain dwell rows fall through to _kindMeta(kind).
function _categoryMeta(category, kind) {
    switch (category) {
        case 'interaction':
            return { cls: 'ef-kind-interaction', symbol: '!', label: 'interaction', itemMod: 'interaction' };
        case 'tamper':
            return { cls: 'ef-kind-tamper', symbol: '!', label: 'tamper', itemMod: 'tamper' };
        case 'person_at_bike':
            return { cls: 'ef-kind-person_at_bike', symbol: '⚑', label: 'person at bike', itemMod: 'person_at_bike' };
        default:
            return _kindMeta(kind);
    }
}

function _emaBar(ema) {
    if (ema == null || isNaN(ema)) return '';
    const pct = Math.max(0, Math.min(100, Math.round(ema * 100)));
    return `<span class="ef-ema-bar" title="EMA: ${ema.toFixed(3)}"><span class="ef-ema-fill" style="width:${pct}%"></span></span><span class="ef-ema-val">${pct}%</span>`;
}

function _escHtml(s) {
    if (s == null) return '';
    return String(s)
        .replace(/&/g, '&amp;')
        .replace(/</g, '&lt;')
        .replace(/>/g, '&gt;')
        .replace(/"/g, '&quot;');
}

function _renderEventFeed() {
    const feed = _el('ef-feed');
    if (!feed) return;

    // Collect all events, newest first, filtered
    const visible = [..._eventsMap.values()]
        .filter(_matchesFilter)
        .sort((a, b) => {
            // Sort by sequence (desc) if available, else by `at` timestamp
            if (a.sequence != null && b.sequence != null) return b.sequence - a.sequence;
            return new Date(b.at || 0) - new Date(a.at || 0);
        });

    const countEl = _el('ef-count');
    if (countEl) {
        countEl.textContent = visible.length + (_eventsFilter ? ' (filtered)' : '');
    }

    if (visible.length === 0) {
        feed.innerHTML = '<div class="ef-empty">No events yet — waiting for activity...</div>';
        return;
    }

    const html = visible.map(evt => {
        // Human headline sentence (event-phrasing.js) replaces the raw
        // object/kind tuple as the row label. The raw stream_id + kind stays in
        // the row's title tooltip and the ef-cam/ef-zone chips (the detail view).
        const phrase  = eventPhrase(evt);
        // Alert-class events (person_at_bike / tamper) style off the phrase
        // CATEGORY, not the raw kind (which is "present" — a theft/tamper signal
        // must never read as a routine green "present"). Plain dwell rows keep the
        // present/absent/gone kind styling and the item modifier tracks the same.
        const km      = _categoryMeta(phrase.category, evt.kind);
        const itemMod = _escHtml(km.itemMod);
        const headline = _escHtml(phrase.headline);
        const rawTuple = _escHtml(`${evt.stream_id || ''} · ${evt.kind || ''}`);
        const camLbl  = _escHtml(_cameraLabel(evt.stream_id));
        const zoneLbl = _escHtml(_zoneLabel(evt.stream_id));
        const rel     = _escHtml(_relativeTime(evt.at));
        const ema     = _emaBar(evt.ema);

        // km.label falls back to the raw event kind for unknown kinds, so it must
        // be escaped before entering the title attribute (an unknown kind could
        // carry a stray quote and break out of the attribute).
        const kmLabel = _escHtml(km.label);
        // Ride-out snooze: an alert that fired while snoozed carries
        // metadata.suppressed === 'snooze'. It is still recorded (the push was
        // held), so render it muted with a small "snoozed" chip.
        const suppressed = (evt.metadata && evt.metadata.suppressed === 'snooze');
        const supClass = suppressed ? ' ef-item--suppressed' : '';
        // On-device VLM incident description (the describe service). When the sidecar
        // has described the event, its amendment arrives on the same SSE feed
        // carrying metadata.description — surface it as a muted italic line.
        const descRaw = ((evt.metadata && evt.metadata.description) || '').trim();
        const descLine = descRaw
            ? `      <div class="ef-desc" title="${_escHtml(descRaw)}">${_escHtml(descRaw)}</div>`
            : '';
        return [
            `<div class="ef-item ef-item--${itemMod}${supClass}" data-id="${_escHtml(evt.event_id)}" title="${rawTuple}">`,
            `  <span class="ef-kind-badge ${km.cls}" title="${kmLabel}">${_escHtml(km.symbol)}</span>`,
            `  <div class="ef-body">`,
            `    <div class="ef-row1">`,
            `      <span class="ef-object">${headline}</span>`,
            suppressed ? `<span class="ef-snoozed-chip" title="alert suppressed by ride-out snooze">🏍️ snoozed</span>` : '',
            `    </div>`,
            `    <div class="ef-row2">`,
            camLbl  ? `<span class="ef-cam">${camLbl}</span>` : '',
            zoneLbl ? `<span class="ef-zone">${zoneLbl}</span>` : '',
            `    </div>`,
            descLine,
            `    <div class="ef-row3">`,
            ema ? `<span class="ef-ema">${ema}</span>` : '',
            `      <span class="ef-time">${rel}</span>`,
            `    </div>`,
            `  </div>`,
            `</div>`,
        ].join('\n');
    }).join('\n');

    feed.innerHTML = html;
}

// ---------------------------------------------------------------------------
// Status indicator
// ---------------------------------------------------------------------------

function _updateEventsStatus(connected) {
    const badge = _el('ef-status');
    if (!badge) return;
    badge.textContent = connected ? 'live' : 'disconnected';
    badge.className = 'ef-status-badge ' + (connected ? 'ef-status-live' : 'ef-status-disc');
}

// ---------------------------------------------------------------------------
// Filter wiring
// ---------------------------------------------------------------------------

function _wireFilter() {
    const input = _el('ef-filter-input');
    if (!input) return;
    let _debounce = null;
    input.addEventListener('input', () => {
        clearTimeout(_debounce);
        _debounce = setTimeout(() => {
            _eventsFilter = input.value.trim();
            _renderEventFeed();
        }, 150);
    });

    const clearBtn = _el('ef-filter-clear');
    if (clearBtn) {
        clearBtn.addEventListener('click', () => {
            input.value = '';
            _eventsFilter = '';
            _renderEventFeed();
        });
    }
}

// ---------------------------------------------------------------------------
// Self-test (DevTools: dashAuth.runSelfTest())
// ---------------------------------------------------------------------------

function runSelfTest() {
    console.group('[dashAuth] self-test');

    const fixtures = [
        {
            event_id: 'aaa-001',
            kind: 'present',
            stream_id: 'cam1/yard/motorcycle',
            metadata: { object_class: 'motorcycle' },
            at: new Date(Date.now() - 10000).toISOString(),
            ema: 0.82,
            raw: 1,
            sequence: 1,
            config_rev: 'r1',
        },
        {
            event_id: 'aaa-002',
            kind: 'absent',
            stream_id: 'cam1/yard/motorcycle',
            metadata: { object_class: 'motorcycle' },
            at: new Date(Date.now() - 5000).toISOString(),
            ema: 0.21,
            raw: 0,
            sequence: 2,
            config_rev: 'r1',
        },
        {
            event_id: 'bbb-001',
            kind: 'present',
            stream_id: 'shelf-cam/zone-a/can',
            metadata: { object_class: 'can' },
            at: new Date(Date.now() - 2000).toISOString(),
            ema: 0.95,
            raw: 1,
            sequence: 3,
            config_rev: 'r2',
        },
        {
            event_id: 'ccc-001',
            kind: 'gone',
            stream_id: 'cam1/street/person',
            metadata: {},
            at: new Date(Date.now() - 60000).toISOString(),
            ema: 0.0,
            raw: 0,
            sequence: 4,
            config_rev: 'r1',
        },
    ];

    // Test JSON parsing
    let pass = true;
    for (const f of fixtures) {
        const raw = JSON.stringify(f);
        try {
            const parsed = JSON.parse(raw);
            if (parsed.event_id !== f.event_id) {
                console.error('FAIL: event_id mismatch', parsed.event_id, f.event_id);
                pass = false;
            }
        } catch (e) {
            console.error('FAIL: JSON parse error', e);
            pass = false;
        }
    }
    console.log(pass ? 'PASS: JSON parse round-trips' : 'FAIL: JSON parse');

    // Test label derivation. Covers BOTH the legacy bare 3-segment
    // camera/zone/object form (no trailing track slot) and the canonical
    // right-anchored key — _streamFields now resolves both correctly.
    const lbl1 = _streamLabel('cam1/yard/motorcycle', { object_class: 'motorcycle' });
    console.assert(lbl1 === 'motorcycle', 'label from metadata', lbl1);

    const lbl2 = _streamLabel('shelf-cam/zone-a/can', {});
    console.assert(lbl2 === 'can', 'label from stream_id last segment (legacy 3-field)', lbl2);

    const cam1 = _cameraLabel('cam1/yard/motorcycle');
    console.assert(cam1 === 'cam1', 'camera segment (legacy 3-field)', cam1);

    const zone1 = _zoneLabel('cam1/yard/motorcycle');
    console.assert(zone1 === 'yard', 'zone segment (legacy 3-field)', zone1);

    // Canonical key with the trailing track slot must resolve identically.
    console.assert(_streamLabel('//camera/motorcycle-zone/motorcycle/', {}) === 'motorcycle', 'canonical String() form label');
    console.assert(_zoneLabel('//camera/motorcycle-zone/motorcycle/') === 'motorcycle-zone', 'canonical String() form zone');

    // Test human phrasing (event-phrasing.js) — the row label must be a sentence,
    // never a raw slash tuple. Mirrors event-phrasing.test.mjs.
    const ph1 = eventPhrase({ kind: 'present', stream_id: '//camera/motorcycle-buffer-zone/person/', metadata: {} });
    console.assert(ph1.headline === 'Person in buffer zone — present', 'phrase: person present', ph1.headline);
    const ph2 = eventPhrase({ kind: 'absent', stream_id: '//camera/motorcycle-zone/motorcycle/', metadata: {} });
    console.assert(ph2.headline === 'Motorcycle — left the zone', 'phrase: motorcycle absent', ph2.headline);
    const ph3 = eventPhrase({ kind: 'present', stream_id: '//camera/motorcycle-buffer-zone/person/', metadata: { alert: 'person_at_bike', dwell_confirmed: '15s' } });
    console.assert(ph3.headline === 'PERSON AT BIKE (dwell 15s)', 'phrase: person-at-bike alert', ph3.headline);
    const ph4 = eventPhrase({ kind: 'present', stream_id: '//camera/motorcycle-buffer-zone/person/', metadata: { alert: 'tamper_posture', path: 'crouch', tier: 'deep' } });
    console.assert(ph4.headline === 'TAMPER: crouched at bike (deep)', 'phrase: tamper crouch', ph4.headline);
    console.assert(!ph1.headline.includes('//') && !/motorcycle-buffer-zone/.test(ph1.headline), 'phrase: no raw tuple leak', ph1.headline);

    // Test relativeTime (just check it returns a string)
    const rel = _relativeTime(new Date(Date.now() - 30000).toISOString());
    console.assert(typeof rel === 'string' && rel.length > 0, 'relativeTime', rel);

    // Test filter matching
    _eventsFilter = 'motorcycle';
    const matchMC  = _matchesFilter(fixtures[0]);
    const matchSh  = _matchesFilter(fixtures[2]);
    console.assert(matchMC  === true,  'filter matches motorcycle event');
    console.assert(matchSh  === false, 'filter skips shelf/can event');
    _eventsFilter = '';

    // Ingest fixtures into map and render to DOM (no-op if panel not present)
    _eventsMap.clear();
    fixtures.forEach(f => _eventsMap.set(f.event_id, f));
    console.assert(_eventsMap.size === 4, 'map size after ingest');

    // Test dedup: same event_id again
    _eventsMap.set(fixtures[0].event_id, { ...fixtures[0], ema: 0.99 });
    console.assert(_eventsMap.size === 4, 'map size unchanged after dedup');
    console.assert(_eventsMap.get(fixtures[0].event_id).ema === 0.99, 'dedup: newer wins');

    _eventsMap.clear();

    console.log('[dashAuth] self-test complete');
    console.groupEnd();
}

// ---------------------------------------------------------------------------
// Bootstrap
// ---------------------------------------------------------------------------

async function _boot() {
    _wireFilter();
    _wireSignIn();

    const anonymous = await whoami();
    if (anonymous.status === 200 && anonymous.auth === 'none') {
        // No sign-in needed — auth gate stays hidden, connect events directly
        console.info('[auth] dashboard runs without auth');
        _authMode = 'none';
        _setAuthPanelVisible(false);
        _authReady = true;
        _authReadyResolve();
        _connectEventsSSE();
        return;
    }
    _authMode = 'token';

    const saved = _storedToken();
    if (saved) {
        const status = await checkToken(saved);
        if (status === 204) {
            _signedIn(saved);
            return;
        }
        if (status === 401) _storeToken(null);
    }
    _setAuthPanelVisible(true);
    // _signedIn() resolves the ready promise once a token is accepted.
}

document.addEventListener('DOMContentLoaded', _boot);

// ---------------------------------------------------------------------------
// Public API (window.dashAuth) for manual testing and monitor.html integration
// ---------------------------------------------------------------------------

window.dashAuth = {
    /** Authenticated fetch — use instead of raw fetch() for dashboard REST calls. */
    fetch: authFetch,
    /** Build a URL with ?access_token= for EventSource/WebSocket streams. */
    streamUrl: buildStreamUrl,
    /** Resolves once auth state is resolved; streams should wait for it. */
    whenReady: () => _authReadyPromise,
    /** True once auth state is resolved (token accepted or no auth). */
    get ready() { return _authReady; },
    /** "none" or "token" once /whoami answered, else null. */
    get mode() { return _authMode; },
    /** Current dashboard token, or null. */
    get token() { return _token; },
    /** Forget the stored token and show the sign-in panel. */
    signOut: _signOut,
    /** Self-test: exercises JSON parsing, label derivation, and filter logic. */
    runSelfTest,
    /** Force-reconnect the events SSE. */
    reconnectEvents: _connectEventsSSE,
    /**
     * Human wording for a presence event → { headline, category }. Exposed so
     * monitor.html's (non-module) inline script can render history rows with the
     * same phrasing as this module's live feed, from one source of truth.
     */
    eventPhrase,
};
