import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import test from 'node:test';

const require = createRequire(import.meta.url);
const filters = require('./event-history-filter.js');

test('alert categories take precedence over underlying person transition', () => {
    const tamper = {
        alert_category: 'tamper',
        dwell_kind: 'present',
        stream: { object: 'person' },
    };
    assert.equal(filters.eventTypeKey(tamper), 'tamper');
});

test('interaction category and verifier status are filterable', () => {
    const interaction = {
        alert_category: 'interaction',
        verifier_status: 'supported',
        dwell_kind: 'present',
        stream: { object: 'person' },
    };
    assert.equal(filters.eventTypeKey(interaction), 'interaction');
    assert.equal(filters.matches(interaction, 'interaction', 'supported'), true);
});

test('event type and VLM review filters compose', () => {
    const event = {
        alert_category: 'tamper',
        vlm_alert_validity: 'invalidated',
    };
    assert.equal(filters.matches(event, 'tamper', 'invalidated'), true);
    assert.equal(filters.matches(event, 'person_at_bike', 'invalidated'), false);
    assert.equal(filters.matches(event, 'tamper', 'supported'), false);
});

test('default refresh preserves older deep-linked detail', () => {
    const selected = 'older-than-four-hours';
    const defaultWindow = [{ id: 'recent' }];
    assert.equal(filters.shouldClearSelection(false, selected, defaultWindow), false);
    assert.equal(filters.shouldClearSelection(true, selected, defaultWindow), true);
});
