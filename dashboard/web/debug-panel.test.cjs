'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const test = require('node:test');
const debugPanel = require('./debug-panel.js');

function fakeElement() {
    const classes = new Set();
    const attrs = {};
    const listeners = {};
    return {
        focused: false,
        classList: {
            toggle(name, force) {
                const on = force === undefined ? !classes.has(name) : Boolean(force);
                if (on) classes.add(name); else classes.delete(name);
            },
            contains: (name) => classes.has(name),
        },
        setAttribute: (k, v) => { attrs[k] = v; },
        getAttribute: (k) => attrs[k],
        addEventListener(type, fn) { (listeners[type] = listeners[type] || []).push(fn); },
        focus() { this.focused = true; },
        fire(type, event = {}) { (listeners[type] || []).forEach((fn) => fn(event)); },
    };
}

function fakeStorage(initial = {}) {
    const data = { ...initial };
    return {
        data,
        getItem: (k) => (k in data ? data[k] : null),
        setItem: (k, v) => { data[k] = String(v); },
        removeItem: (k) => { delete data[k]; },
    };
}

function setup({ storage = fakeStorage(), hash = '', narrow = false } = {}) {
    const panel = fakeElement();
    const closeButton = fakeElement();
    const toggleButton = fakeElement();
    const doc = fakeElement();
    const controller = debugPanel.create({
        panel, closeButton, toggleButton, storage, hash, document: doc,
        isNarrow: () => narrow,
    });
    return { panel, closeButton, toggleButton, doc, storage, controller };
}

const key = debugPanel.STORAGE_KEY;

test('panel is open by default on wide screens and closed on narrow ones', () => {
    assert.equal(setup().controller.isOpen(), true);
    const wide = setup();
    assert.equal(wide.panel.classList.contains('dp-hidden'), false);
    const narrow = setup({ narrow: true });
    assert.equal(narrow.controller.isOpen(), false);
    assert.equal(narrow.panel.classList.contains('dp-hidden'), true);
});

test('the X button closes the panel, remembers it, and hands focus to the toggle', () => {
    const t = setup();
    t.closeButton.fire('click');
    assert.equal(t.controller.isOpen(), false);
    assert.equal(t.panel.classList.contains('dp-hidden'), true);
    assert.equal(t.panel.getAttribute('aria-hidden'), 'true');
    assert.equal(t.toggleButton.getAttribute('aria-pressed'), 'false');
    assert.equal(t.storage.data[key], '1');
    assert.equal(t.toggleButton.focused, true);
});

test('a remembered close survives a reload, and the toggle reopens it', () => {
    const storage = fakeStorage({ [key]: '1' });
    const t = setup({ storage });
    assert.equal(t.controller.isOpen(), false);
    t.toggleButton.fire('click');
    assert.equal(t.controller.isOpen(), true);
    assert.equal(t.panel.classList.contains('dp-hidden'), false);
    assert.equal(t.storage.data[key], '0');
});

test('an explicit open is the only way to see the panel on a phone', () => {
    const t = setup({ narrow: true });
    t.toggleButton.fire('click');
    assert.equal(t.controller.isOpen(), true);
    assert.equal(t.panel.classList.contains('dp-force-show'), true);
    t.closeButton.fire('click');
    assert.equal(t.panel.classList.contains('dp-force-show'), false);
    assert.equal(t.controller.isOpen(), false);
});

test('Escape closes the open panel and is consumed', () => {
    const t = setup();
    let prevented = false;
    t.doc.fire('keydown', { key: 'Escape', target: fakeElement(), preventDefault() { prevented = true; } });
    assert.equal(t.controller.isOpen(), false);
    assert.equal(prevented, true);
});

test('Escape is ignored while typing in a field, when already closed, or for other keys', () => {
    const t = setup();
    t.doc.fire('keydown', { key: 'Escape', target: { tagName: 'INPUT' } });
    assert.equal(t.controller.isOpen(), true);
    t.doc.fire('keydown', { key: 'Enter', target: fakeElement() });
    assert.equal(t.controller.isOpen(), true);
    t.doc.fire('keydown', { key: 'Escape', target: fakeElement(), defaultPrevented: true });
    assert.equal(t.controller.isOpen(), true);

    const closed = setup({ storage: fakeStorage({ [key]: '1' }) });
    let prevented = false;
    closed.doc.fire('keydown', { key: 'Escape', target: fakeElement(), preventDefault() { prevented = true; } });
    assert.equal(prevented, false);
});

test('#debug=show and #debug=full open the panel and clear a stored close', () => {
    for (const hash of ['#debug=show', '#debug=full', '#live=mse&debug=show']) {
        const t = setup({ storage: fakeStorage({ [key]: '1' }), hash, narrow: true });
        assert.equal(t.controller.isOpen(), true, hash);
        assert.equal(t.panel.classList.contains('dp-force-show'), true, hash);
    }
    assert.equal(setup({ hash: '#debug=nope' }).storage.data[key], undefined);
});

test('blocked storage does not break open and close', () => {
    const storage = {
        getItem() { throw new Error('denied'); },
        setItem() { throw new Error('denied'); },
        removeItem() { throw new Error('denied'); },
    };
    const t = setup({ storage });
    assert.doesNotThrow(() => t.closeButton.fire('click'));
    assert.equal(t.controller.isOpen(), true, 'falls back to the default when nothing can be saved');
});

test('monitor.html wires the panel: script, close and toggle buttons, accessible names', () => {
    const html = fs.readFileSync(require.resolve('./monitor.html'), 'utf8');
    assert.match(html, /<script src="\/debug-panel\.js"><\/script>/);
    assert.match(html, /<button id="debug-panel-close" type="button"[^>]*aria-label="Close debug panel"/);
    assert.match(html, /<button class="btn secondary" id="debug-toggle" type="button"/);
    assert.match(html, /window\.debugPanel\.create\(\{[\s\S]*?closeButton: document\.getElementById\('debug-panel-close'\)/);
    assert.doesNotMatch(html, /event-modal-backdrop/, 'the dead VLM prompt modal is gone');
});
